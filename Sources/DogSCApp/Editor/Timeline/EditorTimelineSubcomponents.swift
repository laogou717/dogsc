import AVFoundation
import AppKit
import RecorderCore
import SwiftUI

/// The ruler's ticks and labels as an Equatable value view: only a zoom,
/// scroll or length change redraws it, never a clip drag.
struct EditorRulerTicks: View, Equatable {
    let width: CGFloat
    let duration: TimeInterval
    let preparedRange: ClosedRange<CGFloat>
    let scaleLayers: [EditorTimelineRulerScaleLayer]
    let labelStep: TimeInterval?

    var body: some View {
        // The ruler is a small, viewport-bounded drawing. Rendering it in
        // the current display pass avoids the blank asynchronous frame
        // that used to appear while its size changed during zoom.
        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            let safeDuration = max(duration, 0.001)
            for layer in scaleLayers where layer.opacity > 0.001 {
                let ticks = EditorTimelineRulerPresentation.visibleTicks(
                    majorStep: layer.majorStep,
                    duration: duration,
                    width: width,
                    visibleRange: preparedRange,
                    guardBand: 0
                )
                var majorPath = Path()
                var minorPath = Path()
                var layerContext = context
                layerContext.opacity = layer.opacity
                for tick in ticks {
                    let rawX = width * CGFloat(tick.time / safeDuration) - preparedRange.lowerBound
                    let x = min(max(rawX, 0), max(size.width - 0.5, 0)) + 0.5
                    if tick.isMajor {
                        majorPath.move(to: CGPoint(x: x, y: size.height - 12))
                        majorPath.addLine(to: CGPoint(x: x, y: size.height - 2))
                        let labelX = min(max(x + 4, 0), max(size.width - 42, 0))
                        if layer.majorStep == labelStep {
                            context.draw(
                                Text(Self.label(tick.time))
                                    .font(.appUI(size: 10, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(EditorTheme.tertiaryText),
                                at: CGPoint(x: labelX, y: 10),
                                anchor: .topLeading
                            )
                        }
                    } else {
                        minorPath.move(to: CGPoint(x: x, y: size.height - 7))
                        minorPath.addLine(to: CGPoint(x: x, y: size.height - 2))
                    }
                }
                layerContext.stroke(majorPath, with: .color(EditorTheme.chrome(0.20)), lineWidth: 1)
                layerContext.stroke(minorPath, with: .color(EditorTheme.chrome(0.09)), lineWidth: 1)
            }
        }
    }

    /// Ruler marks drop zero hundredths: "0:18", but "0:18.50".
    static func label(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((time * 100).rounded()), 0)
        let minutes = centiseconds / 6_000
        let seconds = (centiseconds / 100) % 60
        let fraction = centiseconds % 100
        return fraction == 0
            ? String(format: "%d:%02d", minutes, seconds)
            : String(format: "%d:%02d.%02d", minutes, seconds, fraction)
    }
}

/// Frames of a main-track inserted video across the part it plays, with its
/// name, in the video colour so it reads apart from the recording.
struct InsertedMediaFilmstrip: View {
    let media: InsertedMedia
    let sourceStart: TimeInterval
    let sourceDuration: TimeInterval
    let visibleRange: ClosedRange<CGFloat>
    let priorityRange: ClosedRange<CGFloat>
    let isEnabled: Bool

    var body: some View {
        GeometryReader { proxy in
            let tile = max(proxy.size.height * 16 / 9, 24)
            let count = min(max(Int(ceil(proxy.size.width / tile)), 1), 48)
            // Every HTML motion thumbnail is a WebKit snapshot taken on the
            // main thread through one shared page, so they can only be made
            // one at a time. Build the tiles on screen and leave the rest of
            // the clip's width empty: a clip wider than the viewport used to
            // queue up to 48 snapshots and freeze the window.
            let first = max(Int(floor(max(visibleRange.lowerBound, 0) / tile)), 0)
            let last = min(Int(ceil(min(visibleRange.upperBound, proxy.size.width) / tile)), count)
            ZStack(alignment: .topLeading) {
                EditorConsole.Track.video.soft
                if last > first {
                    ForEach(first..<last, id: \.self) { index in
                        let origin = CGFloat(index) * tile
                        InsertedMediaFrame(
                            media: media,
                            time: media.stillRole != nil ? 0 : sourceStart + sourceDuration * (Double(index) + 0.5) / Double(count),
                            // Tiles under the playhead's neighbourhood render
                            // first; the rest wait for the window to settle.
                            isEnabled: isEnabled
                                && (origin + tile > priorityRange.lowerBound && origin < priorityRange.upperBound
                                    || visibleRange.contains(origin))
                        )
                        .frame(width: tile, height: proxy.size.height)
                        .clipped()
                        .offset(x: origin)
                    }
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipped()
            .overlay(EditorConsole.Track.video.fill.opacity(0.18))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if media.stillRole == .freeze {
                        AppLineIcon(kind: .freezeFrame, size: 11)
                    } else {
                        EditorSymbol(media.motionPath == nil ? "film" : "sparkles", size: 9).font(.system(size: 9, weight: .semibold))
                    }
                    Text(media.name).font(.appUI(size: 10, weight: .semibold)).lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(Capsule().fill(EditorConsole.Track.video.stroke.opacity(0.9)))
                .padding(4)
            }
        }
    }
}

private struct InsertedMediaFrame: View {
    let media: InsertedMedia
    let time: TimeInterval
    /// False while playing, dragging or off screen. An already decoded picture
    /// stays on screen; only new work is withheld.
    let isEnabled: Bool
    @State private var image: NSImage?

    private var key: String {
        "\(media.motionPath ?? media.imagePath ?? media.path)|\(Int(time * 10))|" + String(describing: media.properties.sorted { $0.key < $1.key })
            + String(describing: media.elementEdits.sorted { $0.key < $1.key })
    }

    var body: some View {
        ZStack {
            EditorConsole.Track.video.soft
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .task(id: "\(isEnabled)|\(key)") {
            guard isEnabled else { return }
            if let motion = media.motionPath {
                // EDT-071: a live HTML motion shows its own page, with its
                // current fields, not the black stand-in.
                image = await InsertedMediaFrameCache.shared.motionFrame(key: key, path: motion, properties: media.properties,
                                                                         edits: media.elementEdits, time: time)
            } else if let path = media.imagePath {
                image = await InsertedMediaFrameCache.shared.imageFrame(path: path, time: time)
            } else {
                image = await InsertedMediaFrameCache.shared.frame(path: media.path, time: time)
            }
        }
    }
}

actor InsertedMediaFrameCache {
    static let shared = InsertedMediaFrameCache()
    private var frames: [String: NSImage] = [:]
    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    /// One context for every motion thumbnail. Building a CIContext per frame
    /// stood up a whole GPU pipeline 48 times over for a single clip.
    @MainActor private static let motionContext = CIContext(options: [.cacheIntermediates: false])

    func imageFrame(path: String, time: TimeInterval) -> NSImage? {
        let key = "image:\(path)|\(Int(time * 10))"
        if let cached = frames[key] { return cached }
        guard let frame = ImageMediaFrameCache.shared.frame(at: ProjectFiles.url(path), time: time) else { return nil }
        let scale = min(240 / max(frame.extent.width, frame.extent.height), 1)
        let thumbnail = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = imageContext.createCGImage(thumbnail, from: thumbnail.extent) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if frames.count > 600 { frames.removeAll() }
        frames[key] = image
        return image
    }

    func motionFrame(key: String, path: String, properties: [String: AnimationPropertyValue],
                     edits: [String: MotionElementEdit], time: TimeInterval) async -> NSImage? {
        if let cached = frames[key] { return cached }
        let resolved = ProjectFiles.resolve(path)
        let rendered = await Self.renderMotion(path: resolved, properties: properties, edits: edits, time: time)
        guard let rendered else { return nil }
        let image = NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
        if frames.count > 600 { frames.removeAll() }
        frames[key] = image
        return image
    }

    @MainActor
    private static func renderMotion(path: String, properties: [String: AnimationPropertyValue],
                                     edits: [String: MotionElementEdit], time: TimeInterval) async -> CGImage? {
        guard let ci = await HTMLMotion.image(path: path, properties: properties, time: time,
                                              pixelSize: CGSize(width: 256, height: 144), edits: edits) else { return nil }
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: ci.extent)
        return motionContext.createCGImage(ci.composited(over: black), from: ci.extent)
    }

    func frame(path: String, time: TimeInterval) async -> NSImage? {
        let key = "\(path)|\(Int(time * 10))"
        if let cached = frames[key] { return cached }
        let asset = AVURLAsset(url: ProjectFiles.url(path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cg = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if frames.count > 600 { frames.removeAll() }
        frames[key] = image
        return image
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

    @ViewBuilder
    func mainTrackDropMarker(
        width: CGFloat,
        isAppendingAtEnd: Bool = false,
        endAppendReserve: CGFloat = 0,
        duration: TimeInterval
    ) -> some View {
        if let x = mainTrackDropX {
            let time = mainTrackDropTime(atX: x, width: width, duration: duration)
            let markerX = CGFloat(time / max(duration, 0.001)) * width
            EditorMainTrackDropMarkerOverlay(
                dropPreview: recordingDropPreview,
                markerX: markerX,
                width: width,
                isAppendingAtEnd: isAppendingAtEnd,
                endAppendReserve: endAppendReserve,
                duration: duration,
                primaryTimelineHeight: primaryTimelineHeight
            )
        }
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

    /// Videos, images and HTML motions go into the main track; audio, and
    /// anything else dropped there, goes on a layer of its own. The drop point
    /// and the marked span are all this has to say — the placement interface
    /// knows what to do with them.
    func insertAssetOnMainTrack(_ id: UUID, atX x: CGFloat, width: CGFloat, duration: TimeInterval,
                                sourceRange: ClosedRange<TimeInterval>? = nil) {
        let time = mainTrackDropTime(atX: x, width: width, duration: duration)
        editorStore.placeMediaAssetAt(id, time, lane: .mainTrack, sourceRange: sourceRange)
    }
}

/// Observes `EditorRecordingDropPreview` locally so inspecting dragged recordings
/// only redraws the drop marker instead of the full timeline tree.
private struct EditorMainTrackDropMarkerOverlay: View {
    let dropPreview: EditorRecordingDropPreview
    let markerX: CGFloat
    let width: CGFloat
    let isAppendingAtEnd: Bool
    let endAppendReserve: CGFloat
    let duration: TimeInterval
    let primaryTimelineHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            if isAppendingAtEnd, endAppendReserve > 24 {
                let slotWidth = max(endAppendReserve - 10, 64)
                let slotX = width - endAppendReserve + 6
                let seamX = width - endAppendReserve
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(RecordingDesign.accentSoft)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(RecordingDesign.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    }
                    .overlay {
                        HStack(spacing: 4) {
                            AppLineIcon(kind: .plus, size: 12)
                            Text(dropPreview.item?.label ?? appLocalized("添加到末尾"))
                                .font(.appUI(size: 11, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(RecordingDesign.accent)
                        .padding(.horizontal, 8)
                    }
                    .frame(width: slotWidth, height: max(primaryTimelineHeight - 10, 24))
                    .offset(x: slotX, y: 5)
                Rectangle()
                    .fill(RecordingDesign.accent)
                    .frame(width: 2, height: max(primaryTimelineHeight - 4, 0))
                    .offset(x: seamX - 1, y: 2)
                Circle()
                    .fill(RecordingDesign.accent)
                    .frame(width: 8, height: 8)
                    .offset(x: seamX - 4, y: -2)
            } else if let item = dropPreview.item {
                let ghostWidth = min(max(CGFloat((item.duration ?? duration / 5) / max(duration, 0.001)) * width, 100), 300)
                let ghostX = min(markerX, max(width - ghostWidth, 0))
                RoundedRectangle(cornerRadius: 8)
                    .fill(RecordingDesign.accentSoft)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(RecordingDesign.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    }
                    .overlay {
                        Text(item.label).font(.appUI(size: 12, weight: .medium)).lineLimit(1)
                            .foregroundStyle(RecordingDesign.accent).padding(.horizontal, 8)
                    }
                    .frame(width: ghostWidth, height: max(primaryTimelineHeight - 12, 0))
                    .offset(x: ghostX, y: 6)
                Rectangle().fill(RecordingDesign.accent).frame(width: 2, height: max(primaryTimelineHeight - 4, 0))
                    .offset(x: markerX - 1, y: 2)
                Circle().fill(RecordingDesign.accent).frame(width: 8, height: 8).offset(x: markerX - 4, y: -2)
            } else {
                Rectangle()
                    .fill(EditorTheme.accent)
                    .frame(width: 2, height: primaryTimelineHeight)
                    .offset(x: markerX - 1)
                Text(appLocalized("插入到这里"))
                    .font(.appUI(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(Capsule().fill(EditorTheme.accent))
                    .offset(x: min(markerX + 4, max(width - 74, 0)), y: 4)
            }
        }
        .allowsHitTesting(false)
    }
}
