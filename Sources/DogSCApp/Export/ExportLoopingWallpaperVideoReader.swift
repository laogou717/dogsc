import AVFoundation
import CoreImage
import Foundation

/// Serial, forward-only decoder used by the export video queue. The wallpaper
/// loops against output time and is intentionally silent; project audio remains
/// exclusively owned by the recorded system/microphone tracks.
final class ExportLoopingWallpaperVideoReader: @unchecked Sendable {
    private let source: LoadedVideoAsset
    private let role: ExportAssetRole
    private let duration: TimeInterval
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var nextSample: CMSampleBuffer?
    private var currentBuffer: CVPixelBuffer?
    private var loopIndex: Int = -1
    private var currentLocalTime: TimeInterval = -1

    init(source: LoadedVideoAsset, role: ExportAssetRole = .wallpaper) throws {
        self.source = source
        self.role = role
        duration = source.timeRange.duration.seconds
        guard duration.isFinite, duration > 0 else {
            throw VideoExporterError.unusableMediaRange(role)
        }
    }

    deinit {
        close()
    }

    func close() {
        reader?.cancelReading()
        reader = nil
        output = nil
        nextSample = nil
        currentBuffer = nil
        currentLocalTime = -1
        loopIndex = -1
    }

    func frame(
        at outputTime: TimeInterval,
        cancellation: ExportCancellationLatch? = nil,
        onProgress: (() -> Void)? = nil
    ) throws -> (image: CIImage, buffer: CVPixelBuffer)? {
        let safeOutputTime = max(outputTime.isFinite ? outputTime : 0, 0)
        let nextLoopIndex = Int(floor(safeOutputTime / duration))
        let targetLocal = safeOutputTime.truncatingRemainder(dividingBy: duration)
        if reader == nil || nextLoopIndex != loopIndex || targetLocal < currentLocalTime {
            try resetReader(startingAt: targetLocal)
            loopIndex = nextLoopIndex
        }
        currentLocalTime = targetLocal

        while true {
            if cancellation?.isRequested == true {
                throw VideoExporterError.cancelled
            }
            let keepGoing = autoreleasepool { () -> Bool in
                guard let sample = nextSample else { return false }
                let localSampleTime = sample.presentationTimeStamp.seconds
                    - source.timeRange.start.seconds
                guard localSampleTime <= targetLocal + 0.000_5 else { return false }
                currentBuffer = sample.imageBuffer
                nextSample = output?.copyNextSampleBuffer()
                onProgress?()
                return true
            }
            if !keepGoing { break }
        }
        if currentBuffer == nil, let sample = nextSample {
            currentBuffer = sample.imageBuffer
        }
        if reader?.status == .failed {
            throw reader?.error
                ?? VideoExporterError.cannotReadMediaTrack(
                    role: role,
                    media: .video
                )
        }
        guard let currentBuffer else { return nil }
        let oriented = VideoExporter.orientVideoFrameForDisplay(
            CIImage(cvPixelBuffer: currentBuffer),
            preferredTransform: source.preferredTransform
        )
        return (oriented, currentBuffer)
    }

    private func resetReader(startingAt localTime: TimeInterval) throws {
        reader?.cancelReading()
        reader = nil
        output = nil
        nextSample = nil
        currentBuffer = nil

        let reader = try AVAssetReader(asset: source.asset)
        let preroll = max(localTime - 0.1, 0)
        let clampedOffset = min(preroll, max(duration - 0.001, 0))
        if clampedOffset > 0.05 {
            let start = source.timeRange.start + CMTime(seconds: clampedOffset, preferredTimescale: 600)
            let remaining = max(source.timeRange.end - start, CMTime(seconds: 0.001, preferredTimescale: 600))
            reader.timeRange = CMTimeRange(start: start, duration: remaining)
        } else {
            reader.timeRange = source.timeRange
        }
        let output = AVAssetReaderTrackOutput(
            track: source.track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VideoExporterError.cannotReadMediaTrack(
                role: role,
                media: .video
            )
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error
                ?? VideoExporterError.cannotReadMediaTrack(
                    role: role,
                    media: .video
                )
        }
        self.reader = reader
        self.output = output
        nextSample = output.copyNextSampleBuffer()
        currentBuffer = nil
        currentLocalTime = -1
    }
}
