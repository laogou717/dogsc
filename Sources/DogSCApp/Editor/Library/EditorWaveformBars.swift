import AVFoundation
import AppKit
import ImageIO
import os
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct WaveformBars: View {
    let samples: [Double]
    var ink: Color = .white.opacity(0.85)

    var body: some View {
        Bars(samples: samples).fill(ink).accessibilityHidden(true)
    }

    nonisolated static func peaks(_ values: [Double], columns: Int) -> [Double] {
        guard columns > 0, !values.isEmpty else { return [] }
        guard columns < values.count else { return values }
        return (0..<columns).map { index in
            let lo = index * values.count / columns
            let hi = (index + 1) * values.count / columns
            return values[lo..<hi].max() ?? 0
        }
    }

    struct Bars: Shape {
        let samples: [Double]

        func path(in rect: CGRect) -> Path {
            var path = Path()
            guard !samples.isEmpty, rect.width.isFinite, rect.width > 0, rect.height > 0 else { return path }
            let values = WaveformBars.peaks(samples, columns: max(1, Int(rect.width / 3)))
            let step = rect.width / CGFloat(values.count)
            let bar = min(step * 0.62, 2.5)
            let gain = EditorTimelineWaveformPresentation.displayAmplitudeGain(samples: samples)
            for (index, value) in values.enumerated() {
                let level = value.isFinite ? min(max(value * gain, 0), 1) : 0
                let height = max(1, rect.height * level)
                let box = CGRect(x: rect.minX + (CGFloat(index) + 0.5) * step - bar / 2,
                                 y: rect.midY - height / 2, width: bar, height: height)
                path.addRoundedRect(in: box, cornerSize: CGSize(width: bar / 2, height: bar / 2))
            }
            return path
        }
    }
}

actor MediaThumbnailDecodeGate {
    static let shared = MediaThumbnailDecodeGate(limit: 3)
    var permits: Int
    var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        permits = max(limit, 1)
    }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

actor MediaThumbnailCache {
    static let shared = MediaThumbnailCache()
    final class Entry {
        let version: String
        let image: NSImage
        init(_ version: String, _ image: NSImage) { self.version = version; self.image = image }
    }
    private nonisolated(unsafe) let images: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 180
        cache.totalCostLimit = 96 * 1_024 * 1_024
        return cache
    }()
    private nonisolated(unsafe) let recordingImages: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    let metadataLock = OSAllocatedUnfairLock(initialState: MetadataCache())
    struct MetadataCache: Sendable {
        var waveforms: [String: (version: String, samples: [Double])] = [:]
        var durations: [String: (version: String, seconds: Double)] = [:]
    }
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let videoDecodeGate = MediaThumbnailDecodeGate.shared

    nonisolated static func motionSize(canvas: CanvasStyle, source: CGSize?) -> CGSize {
        let crop = canvas.crop.clamped()
        let adaptive = source.flatMap { size -> Double? in
            guard size.width > 0, size.height > 0 else { return nil }
            return size.width / size.height * crop.width / crop.height
        }
        let ratio = canvas.resolvedFixedAspectRatio ?? adaptive ?? 16.0 / 9
        let width = min(320.0, 320 * ratio)
        return CGSize(width: max(2, width.rounded()), height: max(2, (width / ratio).rounded()))
    }

    nonisolated static func key(for asset: MediaAsset, motionSize: CGSize) -> String {
        let path = ProjectFiles.resolve(asset.path)
        return asset.kind == .animation ? "\(path)\0\(Int(motionSize.width))x\(Int(motionSize.height))" : path
    }

    nonisolated func cachedThumbnail(for asset: MediaAsset, motionSize: CGSize = .init(width: 320, height: 180)) -> NSImage? {
        images.object(forKey: Self.key(for: asset, motionSize: motionSize) as NSString)?.image
    }

    nonisolated func cachedRecordingThumbnail(for url: URL) -> NSImage? {
        recordingImages.object(forKey: url.path as NSString)?.image
    }

    nonisolated func cachedDuration(for path: String) -> Double? {
        metadataLock.withLock { $0.durations[path]?.seconds }
    }

    nonisolated func cachedWaveform(for asset: MediaAsset) -> [Double]? {
        let path = ProjectFiles.resolve(asset.path)
        return metadataLock.withLock { $0.waveforms[path]?.samples }
    }

    func recordingThumbnail(for url: URL) async -> NSImage? {
        let key = url.path as NSString
        let version = MediaFileRevision.key(url)
        if let cached = recordingImages.object(forKey: key), cached.version == version { return cached.image }
        await Self.videoDecodeGate.acquire()
        if Task.isCancelled {
            await Self.videoDecodeGate.release()
            return nil
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 200)
        let cg = try? await generator.image(at: .zero).image
        await Self.videoDecodeGate.release()
        guard let cg, !Task.isCancelled else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let cost = max(cg.width * cg.height * 4, 1)
        recordingImages.setObject(Entry(version, image), forKey: key, cost: cost)
        return image
    }

    nonisolated static func motionScene(for asset: MediaAsset, at time: Double) -> FrameAnimationScene {
        var clip = AnimationClip(id: asset.id, timing: OverlayTiming(startTime: 0, duration: 3600), sourcePath: asset.path)
        clip.width = 1
        return FrameAnimationScene(clip: clip, at: time)
    }

    nonisolated static func nsImage(from image: CIImage, motionPoster: Bool = false) -> NSImage? {
        guard let frame = context.createCGImage(image, from: image.extent) else { return nil }
        let cg = motionPoster ? posterDetail(frame) : frame
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    nonisolated static func posterDetail(_ frame: CGImage) -> CGImage {
        let w = frame.width, h = frame.height
        guard w <= 512, h <= 512, frame.bitsPerComponent == 8, frame.bitsPerPixel == 32,
              let data = frame.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= frame.bytesPerRow * h else { return frame }
        let alpha: Int
        let little = frame.bitmapInfo.contains(.byteOrder32Little)
        switch frame.alphaInfo {
        case .first, .premultipliedFirst: alpha = little ? 3 : 0
        case .last, .premultipliedLast: alpha = little ? 0 : 3
        default: return frame
        }
        var left = w, top = h, right = -1, bottom = -1
        for y in 0..<h {
            let row = bytes + y * frame.bytesPerRow + alpha
            for x in 0..<w where row[x * 4] > 3 {
                left = min(left, x); top = min(top, y)
                right = max(right, x); bottom = max(bottom, y)
            }
        }
        let width = right - left + 1, height = bottom - top + 1
        guard width >= 4, height >= 4, width * 2 <= w, height * 2 <= h else { return frame }
        let pad = CGFloat(max(4, max(width, height) / 8))
        let content = CGRect(x: left, y: top, width: width, height: height)
        let crop = content.insetBy(dx: -max(pad, (CGFloat(w) / 4 - content.width) / 2),
                                   dy: -max(pad, (CGFloat(h) / 4 - content.height) / 2))
            .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return frame.cropping(to: crop) ?? frame
    }

    func thumbnail(for asset: MediaAsset, motionSize: CGSize = .init(width: 320, height: 180)) async -> NSImage? {
        let url = ProjectFiles.url(asset.path)
        let cacheKey = Self.key(for: asset, motionSize: motionSize) as NSString
        let version = MediaFileRevision.key(url)
        if let cached = images.object(forKey: cacheKey), cached.version == version { return cached.image }
        var asset = asset
        asset.path = url.path
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var result: NSImage?
        switch asset.kind {
        case .image:
            result = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: 400,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                      ] as CFDictionary) else { return nil as NSImage? }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
        case .video:
            result = await videoFrame(path: ProjectFiles.resolve(asset.path), fraction: 0.1)
        case .animation:
            let scene = Self.motionScene(for: asset, at: 1)
            if let image = await AnimationFrames.image(
                for: scene, frameRate: 30, pixelSize: motionSize, projectURL: nil) {
                result = await Task.detached(priority: .utility) {
                    Self.nsImage(from: image, motionPoster: true)
                }.value
            }
        case .audio:
            return nil
        }
        if let result {
            let cost = max(Int(result.size.width * result.size.height * 4), 1)
            images.setObject(Entry(version, result), forKey: cacheKey, cost: cost)
        }
        return result
    }

    func videoFrame(path: String, fraction: Double) async -> NSImage? {
        await Self.frame(path: path, fraction: fraction)
    }

    private nonisolated static func frame(path: String, fraction: Double) async -> NSImage? {
        await videoDecodeGate.acquire()
        if Task.isCancelled {
            await videoDecodeGate.release()
            return nil
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 400, height: 400)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let time = CMTime(seconds: max(duration * fraction, 0), preferredTimescale: 600)
        let cg = try? await generator.image(at: time).image
        await videoDecodeGate.release()
        guard let cg, !Task.isCancelled else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func duration(for path: String) async -> Double? {
        let url = URL(fileURLWithPath: path)
        let version = MediaFileRevision.key(url)
        if let cached = metadataLock.withLock({ $0.durations[path] }), cached.version == version { return cached.seconds }
        guard let seconds = try? await AVURLAsset(url: url).load(.duration).seconds,
              seconds.isFinite, seconds > 0 else { return nil }
        metadataLock.withLock { $0.durations[path] = (version, seconds) }
        return seconds
    }

    func waveform(for asset: MediaAsset) async -> [Double] {
        let url = ProjectFiles.url(asset.path)
        let version = MediaFileRevision.key(url)
        if let cached = metadataLock.withLock({ $0.waveforms[url.path] }), cached.version == version {
            return cached.samples
        }
        guard !Task.isCancelled, let input = EditorMediaInput(url),
              let data = await TimelineAudioWaveformCache.shared.waveform(for: input) else { return [] }
        let samples = WaveformBars.peaks(data.samples, columns: 200)
        if !Task.isCancelled { metadataLock.withLock { $0.waveforms[url.path] = (version, samples) } }
        return samples
    }
}

@MainActor
final class EditorMediaPresence {
    static let shared = EditorMediaPresence()
    var missing: [String: Bool] = [:]
    var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.missing.removeAll() }
        }
    }

    func isMissing(_ path: String) -> Bool {
        if let known = missing[path] { return known }
        let value = !FileManager.default.fileExists(atPath: path)
        missing[path] = value
        return value
    }

    func invalidate(_ path: String) { missing.removeValue(forKey: path) }
}

final class EditorMediaGeometryBox {
    var itemFrames: [UUID: CGRect] = [:]
    var contentTop: CGFloat = .infinity
}

@MainActor
final class EditorMediaTapTracker {
    var lastID: UUID?
    var lastTime: TimeInterval = 0

    func reset() { lastID = nil }

    func registerTap(id: UUID) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = lastID == id && (now - lastTime) <= NSEvent.doubleClickInterval
        if isDouble {
            lastID = nil
            lastTime = 0
        } else {
            lastID = id
            lastTime = now
        }
        return isDouble
    }
}

struct EditorHoverStateContainer<Content: View>: View {
    let animated: Bool
    @ViewBuilder let content: (Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        content(isHovered)
            .onHover { inside in
                if animated {
                    withAnimation(SpringMotion.micro) { isHovered = inside }
                } else {
                    isHovered = inside
                }
            }
    }
}

