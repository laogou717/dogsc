import AppKit
import SwiftUI

/// Only the visible document interval plus the usual scroll buffer is backed
/// by a layer. The row still owns the full document coordinate space.
struct TimelineLaneWindow: Equatable {
    let scale: CGFloat
    let origin: CGFloat
    let width: CGFloat
    let viewport: ClosedRange<CGFloat>

    init(documentWidth: CGFloat, viewport: ClosedRange<CGFloat>, scale: CGFloat,
         samplingRange: ClosedRange<CGFloat>? = nil) {
        let range = EditorTimelineViewportPresentation.bufferedDocumentRange(
            documentWidth: documentWidth, visibleRange: samplingRange ?? viewport)
        self.scale = scale
        origin = range.lowerBound
        width = range.upperBound - range.lowerBound
        self.viewport = (viewport.lowerBound - range.lowerBound)...(viewport.upperBound - range.lowerBound)
    }

    func frame(start: Double, duration: Double, minimum: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: start * scale - origin, y: 0, width: max(duration * scale, minimum), height: height)
    }
}

protocol TimelineLaneContent: Equatable, Sendable {
    var audioInputs: [EditorMediaInput] { get }
    @MainActor func draw(in view: TimelineDrawingView)
}

extension TimelineLaneContent {
    var audioInputs: [EditorMediaInput] { [] }
}

struct TimelineLaneDrawing<Content: TimelineLaneContent>: NSViewRepresentable, Equatable {
    nonisolated let content: Content

    func makeNSView(context: Context) -> LaneView { LaneView(frame: .zero) }
    func updateNSView(_ view: LaneView, context: Context) { view.update(content) }
    static func dismantleNSView(_ view: LaneView, coordinator: ()) { view.stop() }

    final class LaneView: TimelineDrawingView {
        private var content: Content?
        private var loaded: [EditorMediaFileVersion] = []
        private var loading: Task<Void, Never>?
        private var renderedSize = CGSize.zero

        func stop() {
            loading?.cancel()
            loading = nil
        }

        func update(_ content: Content) {
            guard content != self.content else { return }
            self.content = content
            clearPosters()
            let inputs = content.audioInputs
            let versions = inputs.map(\.version)
            if versions != loaded {
                stop()
                loaded = versions
                let active = Set(versions)
                audio = audio.filter { active.contains($0.key) }
                let missing = inputs.filter { audio[$0.version] == nil }
                if !missing.isEmpty {
                    loading = Task { @MainActor [weak self] in
                        let cache = TimelineAudioWaveformCache.shared
                        let existing = cache.cached()
                        guard !Task.isCancelled else { return }
                        self?.audio.merge(existing.filter { active.contains($0.key) }) { _, v in v }
                        self?.redraw()
                        for input in missing where existing[input.version] == nil {
                            guard !Task.isCancelled else { return }
                            let value = await cache.waveform(for: input)
                            guard !Task.isCancelled else { return }
                            if let value {
                                self?.audio[input.version] = value
                                self?.redraw()
                            }
                        }
                    }
                }
            }
            // Coalesce new contents and AppKit's following bounds change.
            // During a zoom commit the old bounds still belong to the old row.
            renderedSize = .zero
            needsLayout = true
        }

        override func layout() {
            super.layout()
            if bounds.size != renderedSize { redraw() }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            redraw()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            redraw()
        }

        private func redraw() {
            guard let content, !bounds.isEmpty else { return }
            renderedSize = bounds.size
            drawLayers { content.draw(in: self) }
        }
    }
}

/// In a dense row the non-interactive artwork is inexpensive to reuse when
/// zooming stops. Keep the full controls for active edits and image loaders.
struct TimelineOverlayDrawing: TimelineLaneContent {
    let window: TimelineLaneWindow
    let clips: [TimelineOverlayClip]
    let inputs: [String: EditorMediaInput]

    var audioInputs: [EditorMediaInput] {
        var seen = Set<EditorMediaFileVersion>()
        return clips.compactMap { clip in
            guard clip.kind == .audio, clip.timing.duration * window.scale >= 14,
                  let path = clip.sourcePath, let input = inputs[path],
                  seen.insert(input.version).inserted else { return nil }
            return input
        }
    }

    @MainActor func draw(in view: TimelineDrawingView) {
        let compact = TimelineDrawingView.CompactCues()
        for clip in clips {
            let frame = window.frame(start: clip.timing.startTime, duration: clip.timing.duration,
                                     minimum: 3, height: view.bounds.height)
            view.drawPost(clip, frame: frame, scale: window.scale, selected: false,
                          inputs: inputs, compactCues: compact, viewport: window.viewport)
        }
        view.draw(compact)
    }
}

struct TimelineOverlayLayers {
    private(set) var controls = [TimelineOverlayClip]()
    private(set) var drawn = [TimelineOverlayClip]()

    init(_ clips: [TimelineOverlayClip], compact: Bool, keepsControl: (TimelineOverlayClip) -> Bool) {
        guard compact else { controls = clips; return }
        for clip in clips {
            if keepsControl(clip) { controls.append(clip) }
            else { drawn.append(clip) }
        }
    }
}
