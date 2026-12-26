import AVFoundation
import AppKit
import RecorderCore
import SwiftUI

/// The resting ruler and the temporary zoom surface use identical label
/// metrics, ink and tick placement. Only the visible document range changes.
struct EditorRulerTicks: TimelineLaneContent {
    let width: CGFloat
    let duration: TimeInterval
    let preparedRange: ClosedRange<CGFloat>

    @MainActor func draw(in view: TimelineDrawingView) {
        draw(in: view, origin: -preparedRange.lowerBound, height: view.bounds.height, label: Self.label)
    }

    @MainActor func draw(in view: TimelineDrawingView, origin: CGFloat, height: CGFloat,
                         top: CGFloat = 0, label: (TimeInterval) -> String) {
        let layers = EditorTimelineRulerPresentation.scaleLayers(duration: duration, width: width)
        let step = layers.max { $0.opacity < $1.opacity }?.majorStep
        let scale = width / max(duration, 0.001)
        let clearance = TimelinePlayheadGeometry.knobSize.width / 2 + 4
        guard let panel = view.panel else { return }
        for level in layers where level.opacity > 0.001 {
            let major = CGMutablePath(), minor = CGMutablePath()
            let ticks = EditorTimelineRulerPresentation.visibleTicks(
                majorStep: level.majorStep, duration: duration, width: width,
                visibleRange: preparedRange, guardBand: 0)
            for tick in ticks {
                let x = origin + tick.time * scale
                (tick.isMajor ? major : minor).addRect(
                    CGRect(x: x, y: height - (tick.isMajor ? 10 : 6), width: 1, height: tick.isMajor ? 8 : 4))
                guard tick.isMajor, level.majorStep == step else { continue }
                let title = label(tick.time)
                var start = x + clearance
                if origin + width - start < 80 {
                    let measured = view.labels.width(title, panel.time, panel.muted)
                    start = min(start, origin + width - clearance - measured)
                }
                view.text(title, x: max(origin, start + 0.5), mid: top + 16, width: 90, font: panel.time, color: panel.muted)
            }
            view.fill(major, panel.major, opacity: level.opacity)
            view.fill(minor, panel.minor, opacity: level.opacity)
        }
    }

    /// Ruler marks drop zero hundredths: "0:18", but "0:18.50".
    static func label(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((time * 100).rounded()), 0)
        let minutes = centiseconds / 6_000
        let seconds = (centiseconds / 100) % 60
        let fraction = centiseconds % 100
        return fraction == 0
            ? String(format: "%02d:%02d", minutes, seconds)
            : String(format: "%02d:%02d.%02d", minutes, seconds, fraction)
    }
}

/// Index across the whole clip, allocate views only for the viewport.
/// A fixed cap on the *total* tile count left the rest of a long clip blank.
struct InsertedFilmstripLayout {
    let tile: CGFloat
    let count: Int
    let visible: Range<Int>

    init(size: CGSize, viewport: ClosedRange<CGFloat>) {
        let ideal = max(size.height * 16 / 9, 24)
        let width = max(0, size.width)
        count = max(Int(ceil(width / ideal)), 1)
        tile = max(width / CGFloat(count), 1)
        let first = min(Int(floor(max(0, viewport.lowerBound) / tile)), count)
        let last = min(Int(ceil(min(width, viewport.upperBound) / tile)), count)
        visible = first..<max(first, last)
    }
}

/// Frames of a main-track inserted video across the part it plays, with its
/// name, in the video colour so it reads apart from the recording.
struct InsertedMediaFilmstrip: View {
    let media: InsertedMedia
    let input: EditorMediaInput?
    let sourceStart: TimeInterval
    let sourceDuration: TimeInterval
    let visibleRange: ClosedRange<CGFloat>?
    let priorityRange: ClosedRange<CGFloat>?
    let isEnabled: Bool
    @Environment(\.editorIsActive) private var editorIsActive

    var body: some View {
        GeometryReader { proxy in
            let full = 0...max(0, proxy.size.width)
            let layout = InsertedFilmstripLayout(size: proxy.size, viewport: visibleRange ?? full)
            let priorityRange = self.priorityRange ?? full
            let tile = layout.tile
            ZStack(alignment: .topLeading) {
                EditorTimelineHue.primary.clipFill(.idle)
                ForEach(layout.visible, id: \.self) { index in
                    let origin = CGFloat(index) * tile
                    let fraction = (Double(index) + 0.5) / Double(layout.count)
                    InsertedMediaFrame(
                        media: media, input: input,
                        time: media.stillRole != nil ? 0 : sourceStart + sourceDuration * fraction,
                        isEnabled: isEnabled && editorIsActive,
                        prioritized: origin + tile > priorityRange.lowerBound && origin < priorityRange.upperBound
                    )
                    .frame(width: tile, height: proxy.size.height)
                    .clipped()
                    .offset(x: origin)
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipped()

        }
    }
}

struct InsertedMediaFrame: View {
    let media: InsertedMedia
    let input: EditorMediaInput?
    let time: TimeInterval
    let isEnabled: Bool
    let prioritized: Bool
    @State private var image: NSImage?
    @State private var source: EditorMediaFileVersion?

    private struct Request: Equatable {
        let enabled: Bool
        let version: EditorMediaFileVersion?
        let tick: Int
        let properties: [String: AnimationPropertyValue]
        let edits: [String: MotionElementEdit]
    }

    var body: some View {
        let request = Request(enabled: isEnabled, version: input?.version, tick: Int(time * 10),
                              properties: media.properties, edits: media.elementEdits)
        return ZStack {
            EditorTimelineHue.primary.clipFill(.idle)
            if let input, source == input.version, let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            }
        }
        .task(id: request) {
            guard let input else { return }
            if let tile = TimelineInsertedPictures.shared.cached(version: input.version, media: media, time: time) {
                source = input.version
                image = tile
                return
            }
            guard isEnabled else { return }
            let path = input.url.path
            if !prioritized { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled else { return }
            let result = await InsertedMediaFrameCache.shared.thumbnail(media: media, path: path, time: time)
            if !Task.isCancelled {
                source = input.version
                image = result
                if let result {
                    TimelineInsertedPictures.shared.store(result, version: input.version, media: media, time: time)
                }
            }
        }
    }
}

actor InsertedMediaFrameCache {
    static let shared = InsertedMediaFrameCache()

    func thumbnail(media: InsertedMedia, path: String, time: TimeInterval) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if media.motionPath != nil {
            return await motionFrame(path: path, properties: media.properties, edits: media.elementEdits, time: time)
        }
        if media.imagePath != nil { return imageFrame(path: path, time: time) }
        return await frame(path: path, time: time)
    }

    private let frames: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 64 * 1_024 * 1_024
        cache.countLimit = 600
        return cache
    }()
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private func store(_ cg: CGImage, key: NSString) -> NSImage {
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        frames.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return image
    }

    func imageFrame(path: String, time: TimeInterval) -> NSImage? {
        let url = ProjectFiles.url(path)
        let revision = MediaFileRevision.key(url)
        let key = "image:\(revision)|\(Int(time * 10))" as NSString
        if let cached = frames.object(forKey: key) { return cached }
        guard let frame = ImageMediaFrameCache.shared.frame(at: url, time: time, revision: revision) else { return nil }
        let scale = min(240 / max(frame.extent.width, frame.extent.height), 1)
        let thumbnail = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = imageContext.createCGImage(thumbnail, from: thumbnail.extent) else { return nil }
        return store(cg, key: key)
    }

    func motionFrame(path: String, properties: [String: AnimationPropertyValue],
                     edits: [String: MotionElementEdit], time: TimeInterval) async -> NSImage? {
        let url = ProjectFiles.url(path)
        // Build the string once per asynchronous request, off the UI thread.
        let parameters = String(describing: properties.sorted { $0.key < $1.key })
            + String(describing: edits.sorted { $0.key < $1.key })
        let key = "motion:\(MediaFileRevision.key(url))|\(Int(time * 10))|\(parameters)" as NSString
        if let cached = frames.object(forKey: key) { return cached }
        // Only the WebKit snapshot runs on MainActor. Bake and store the
        // thumbnail on this actor using the same context as still images.
        guard !Task.isCancelled, let ci = await HTMLMotion.image(path: url.path, properties: properties, time: time,
            pixelSize: CGSize(width: 256, height: 144), edits: edits), !Task.isCancelled else { return nil }
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: ci.extent)
        guard let rendered = imageContext.createCGImage(ci.composited(over: black), from: ci.extent),
              !Task.isCancelled else { return nil }
        return store(rendered, key: key)
    }

    func frame(path: String, time: TimeInterval) async -> NSImage? {
        let url = ProjectFiles.url(path)
        let key = "video:\(MediaFileRevision.key(url))|\(Int(time * 10))" as NSString
        if let cached = frames.object(forKey: key) { return cached }
        guard !Task.isCancelled else { return nil }
        let gate = MediaThumbnailDecodeGate.shared
        await gate.acquire()
        if Task.isCancelled || frames.object(forKey: key) != nil {
            await gate.release()
            return frames.object(forKey: key)
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let cg = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        await gate.release()
        guard let cg, !Task.isCancelled else { return nil }
        return store(cg, key: key)
    }
}

extension EditorTimelineView {
    /// Drop time on the main track, snapped to clip edges, the playhead, or
    /// the timeline's end append zone (`endAppendHitZoneWidth` from right edge).
    func mainTrackDropTime(atX x: CGFloat, width: CGFloat, duration: TimeInterval) -> TimeInterval {
        if width > EditorTimelineGeometry.endAppendHitZoneWidth,
           x >= width - EditorTimelineGeometry.endAppendHitZoneWidth {
            return duration
        }
        let raw = EditorTimelineMath.clampedTime(atX: Double(x), width: Double(width), duration: duration)
        return magneticTime(raw, width: width, duration: duration)
    }

    /// EDT-067: a 2 s black card on the main track at the playhead.
    func insertBlackAtPlayhead() {
        let source = sourceDurations
        guard !source.isEmpty else { return }
        playbackController.pause()
        let time = playbackTime
        Task { @MainActor in
            do { try await editorStore.insertBlackOnMainTrack(at: time, sourceDurations: source) }
            catch { onError(error.localizedDescription) }
        }
    }
}
