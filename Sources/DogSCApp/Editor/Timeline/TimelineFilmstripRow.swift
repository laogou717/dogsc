import AppKit
import RecorderCore
import SwiftUI

/// Draw the visible idle cuts together. Keep keying by the underlying file
/// and its time origin, so replacing a source cannot leave its old pictures.
struct TimelineFilmstripRow: NSViewRepresentable {
    struct Cell: Equatable {
        let index: Int
        let segment: ResolvedRecordingSegment
        let frame: CGRect
        let input: EditorMediaInput?
        let offset: TimeInterval
        let name: String?
        let tint: Color?
        let duration: String?
    }

    struct Content: Equatable {
        let window: TimelineLaneWindow
        let cells: [Cell]
        let waveformOnly: Bool
        let hasWaveform: Bool
        let loadFrames: Bool
    }

    let session: EditorMediaSession
    let content: Content

    func makeNSView(context: Context) -> Row { Row(frame: .zero) }

    func updateNSView(_ view: Row, context: Context) {
        view.update(content, session: session)
    }

    static func dismantleNSView(_ view: Row, coordinator: ()) { view.stop() }

    final class Row: TimelineFilmView {
        private weak var session: EditorMediaSession?
        private var content: Content?
        private var loading: Task<Void, Never>?
        private var renderedSize = CGSize.zero

        func stop() {
            loading?.cancel()
            loading = nil
        }

        func update(_ content: Content, session: EditorMediaSession) {
            guard self.session !== session || self.content != content else { return }
            self.session = session
            self.content = content
            redraw()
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
            stop()
            guard let session, let content, !bounds.isEmpty else { return }
            var missing: [Sample] = []
            paint(content, session: session, missing: content.loadFrames ? { missing.append($0) } : nil)
            guard !missing.isEmpty else { return }
            // Coalesce fast scrolls. Fill the actual viewport before the buffer.
            let order = missing
            loading = Task { @MainActor [weak self, weak session] in
                do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
                guard let session else { return }
                var batch = 0
                var last = CACurrentMediaTime()
                for sample in order {
                    guard !Task.isCancelled else { return }
                    let time = TimeInterval(sample.time) / 600
                    if let media = sample.segment.media, let input = sample.input {
                        let picture = await InsertedMediaFrameCache.shared.thumbnail(
                            media: media, path: input.url.path, time: time)
                        guard !Task.isCancelled else { return }
                        if let picture {
                            TimelineInsertedPictures.shared.store(picture, version: input.version, media: media, time: time)
                            batch += 1
                        }
                    } else if sample.segment.media == nil, sample.input != nil {
                        let image = await session.filmstripThumbnail(sourceID: sample.segment.sourceID,
                            atSourceTime: time, tolerance: Double(sample.tolerance) / 600)
                        guard !Task.isCancelled else { return }
                        if image != nil { batch += 1 }
                    }
                    if batch > 0 && CACurrentMediaTime() - last > 0.045 {
                        self?.paint(content, session: session)
                        batch = 0
                        last = CACurrentMediaTime()
                    }
                }
                guard !Task.isCancelled else { return }
                if batch > 0 { self?.paint(content, session: session) }
            }
        }

        private func paint(_ content: Content, session: EditorMediaSession, missing: ((Sample) -> Void)? = nil) {
            renderedSize = bounds.size
            discardSamples()
            let viewport = content.window.viewport
            let height = bounds.height * (content.hasWaveform ? 1 - EditorTimelineClipGeometry.waveformBandFraction : 1)
            var buffer: [Sample] = []
            drawLayers {
                for cell in content.cells {
                    let box = cell.frame
                    let visible = box.maxX > viewport.lowerBound && box.minX < viewport.upperBound
                    rect(box, panel.base, min(8, box.width / 4))
                    if !content.waveformOnly {
                        let target: ((Sample) -> Void)? = if visible || missing == nil { missing } else { { buffer.append($0) } }
                        drawFilm(segment: cell.segment, input: cell.input, session: session,
                                 frame: CGRect(x: box.minX, y: 0, width: box.width, height: height),
                                 leading: true, trailing: true, roundedBottom: !content.hasWaveform, missing: target)
                    } else if !content.hasWaveform, box.width > 106 {
                        text(appLocalized("没有声音"), x: box.midX - 25, mid: box.midY,
                             width: 64, font: panel.font, color: panel.secondary)
                    }
                    if box.width >= 58 {
                        let start = visible ? max(box.minX, viewport.lowerBound) : box.minX
                        badges(frame: box, start: start, waveformOnly: content.waveformOnly, segment: cell.segment,
                               name: cell.name.map { ($0, cell.tint) }, length: cell.duration)
                    }
                }
            }
            if let missing { buffer.forEach(missing) }
        }
    }
}
