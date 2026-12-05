import AVFoundation
import CoreImage
import RecorderCore

/// Beauty never runs on the capture/writer queue. One pending sample replaces
/// older work; both live surfaces receive the same processed image.
final class CameraBeautyPreviewProcessor: @unchecked Sendable {
    private let sinks: [ImmediateCameraPreviewFrameSink]
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "cn.laogou.dogsc.camera-beauty", qos: .userInitiated)
    private var settings: CameraBeautySettings
    private var revision: UInt64 = 0
    private var pending: CMSampleBuffer?
    private var scheduled = false
    // Accessed only on queue. Reuse colour context and output buffers.
    private lazy var profile = try? CoreImageFrameColorProfile(contract: .sdrDesktop)
    private lazy var context = profile?.makeContext(cacheIntermediates: false)
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private let beautyTracker = CameraBeautyTracker()
    private var beautyRevision: UInt64?

    init(sinks: [ImmediateCameraPreviewFrameSink], settings: CameraBeautySettings) {
        self.sinks = sinks
        self.settings = settings
    }

    func setSettings(_ value: CameraBeautySettings) {
        lock.lock()
        let togglesProcessing = settings.isEnabled != value.isEnabled
        settings = value
        // Strength sliders can update faster than one processed frame. Keep
        // presenting while dragging; only an on/off transition invalidates
        // in-flight output (so an old beauty frame cannot replace raw video).
        if togglesProcessing {
            revision &+= 1
            pending = nil
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        revision &+= 1
        pending = nil
        lock.unlock()
        queue.async { [weak self] in self?.pool = nil }
    }

    func enqueue(_ sample: CMSampleBuffer) {
        guard sinks.contains(where: \.isAttached) else { return }
        lock.lock()
        if !settings.isEnabled {
            sinks.forEach { $0.enqueue(sample) }
            lock.unlock()
            return
        }
        pending = sample
        let shouldSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if shouldSchedule { queue.async { [weak self] in self?.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let sample = pending else {
                scheduled = false
                lock.unlock()
                return
            }
            pending = nil
            let settings = settings, revision = revision
            lock.unlock()
            autoreleasepool {
                if beautyRevision != revision {
                    beautyTracker.reset()
                    beautyRevision = revision
                }
                guard let rendered = render(sample, settings: settings) else { return }
                lock.lock()
                if self.revision == revision { sinks.forEach { $0.enqueue(rendered) } }
                lock.unlock()
            }
        }
    }

    private static let maxPreviewEdge: CGFloat = 960

    private func render(_ sample: CMSampleBuffer, settings: CameraBeautySettings) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetImageBuffer(sample), let context, let profile else { return nil }
        let sourceSize = CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
        let longestEdge = max(sourceSize.width, sourceSize.height)
        let downscale = longestEdge > Self.maxPreviewEdge ? Self.maxPreviewEdge / longestEdge : 1.0
        let targetWidth = max(Int((sourceSize.width * downscale).rounded()) & ~1, 2)
        let targetHeight = max(Int((sourceSize.height * downscale).rounded()) & ~1, 2)
        let size = CGSize(width: targetWidth, height: targetHeight)
        if pool == nil || poolSize != size {
            pool = nil
            poolSize = size
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: targetWidth,
                kCVPixelBufferHeightKey as String: targetHeight,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 4] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        // Preserve pixel aspect ratio; only forward clean aperture at 1:1 scale
        // so downscaled preview buffers never inherit unscaled source crop bounds.
        if downscale >= 0.999,
           let cleanAperture = CVBufferCopyAttachment(source, kCVImageBufferCleanApertureKey, nil) {
            CVBufferSetAttachment(buffer, kCVImageBufferCleanApertureKey, cleanAperture, .shouldPropagate)
        }
        if let pixelAspect = CVBufferCopyAttachment(source, kCVImageBufferPixelAspectRatioKey, nil) {
            CVBufferSetAttachment(buffer, kCVImageBufferPixelAspectRatioKey, pixelAspect, .shouldPropagate)
        }
        profile.applyAttachments(to: buffer)
        var inputImage = CIImage(cvPixelBuffer: source)
        if downscale < 0.999 {
            let scaleX = size.width / max(sourceSize.width, 1)
            let scaleY = size.height / max(sourceSize.height, 1)
            inputImage = inputImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        }
        let image = CameraBeautyRenderer.apply(to: inputImage, settings: settings,
            tracking: CameraBeautyFrame(tracker: beautyTracker, time: CMSampleBufferGetPresentationTimeStamp(sample).seconds))
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: profile.outputColorSpace)
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else { return nil }
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &output) == noErr else { return nil }
        return output
    }
}
