import AppKit
import RecorderCore
import SwiftUI

/// The scroll view keeps its real size and scroll position while the user
/// scales. A viewport-sized layer tree draws from the edit's time coordinates
/// without repeatedly laying out controls, hit areas or accessibility views.
@MainActor
final class TimelineScaleProjection: TimelineFilmView {
    private var scene: TimelineScaleScene
    private let reflow: TimelineReflow?
    private var width: CGFloat = 0
    private var origin: CGFloat = 0
    private var scale: CGFloat { width / scene.layout.duration }
    private var visible: ClosedRange<Double> {
        let start = max(0, -origin / scale)
        return start...max(start, min(scene.layout.duration, (bounds.width - origin) / scale))
    }
    private func x(_ time: Double) -> CGFloat { origin + time * scale }
    private var titles = [Int: (String, Color?)]()
    private var lengths = [Double: String]()
    private var rulerLabels = [Double: String]()
    private var waveform: TimelineScaleWaveform?

    init(scene: TimelineScaleScene, reflow: TimelineReflow? = nil) {
        self.reflow = reflow
        self.scene = scene
        super.init(frame: .zero)
        if scene.layout.tracks.contains(where: { if case .post(.audio) = $0.kind { true } else { false } }) {
            audio = TimelineAudioWaveformCache.shared.cached()
        }
        if reflow == nil, let layer, let request = scene.waveform, !request.channels.isEmpty {
            waveform = TimelineScaleWaveform(layer: layer, request: request, last: scene.currentEnvelope)
        }
    }

    required init?(coder: NSCoder) { nil }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { waveform?.cancel() }
        super.viewWillMove(toSuperview: newSuperview)
    }

    func update(viewport: CGRect, mediaWidth: CGFloat, origin: CGFloat) {
        guard mediaWidth.isFinite, mediaWidth > 0, viewport.width > 0, viewport.height > 0,
              viewport != frame || mediaWidth != width || self.origin != origin else { return }
        width = mediaWidth
        self.origin = origin
        if frame != viewport { frame = viewport }
        redraw()
    }

    func reorder(_ scene: TimelineScaleScene) {
        self.scene = scene
        titles.removeAll(keepingCapacity: true)
        redraw()
    }

    /// All sublayers of an identifiable clip share one interrupted motion.
    /// The scale-only path continues to batch small lines into a single path.
    private func place(_ id: EditorSelection, at point: CGPoint) {
        guard let reflow, let layer else { return }
        groupLayers(in: reflow.place(id, at: CGPoint(x: point.x - origin, y: point.y), in: layer))
    }

    private func finishGroup() {
        if reflow != nil { groupLayers(in: nil) }
    }

    private func redraw() {
        guard width > 0 else { return }
        drawLayers {
            ruler()
            primary()
            tracks()
            reflow?.finish()
        }
    }

    private func ruler() {
        let h = scene.scaleHeight
        for band in scene.bands where reflow == nil && band.end > visible.lowerBound && band.start < visible.upperBound {
            let left = max(0, x(band.start))
            let right = min(bounds.width, x(band.end))
            let color = band.hue == .primary ? panel.accent : panel.body
            rect(CGRect(x: left, y: h - 2, width: max(2, right - left), height: 2), color, 0)
        }
        let left = max(0, -origin - 96)
        let range = left...max(left, min(width, bounds.width - origin + 80))
        EditorRulerTicks(width: width, duration: scene.layout.duration, preparedRange: range)
            .draw(in: self, origin: origin, height: h, top: TimelineMarkerStrip.height) { time in
                if let cached = rulerLabels[time] { return cached }
                let label = EditorRulerTicks.label(time)
                rulerLabels[time] = label
                return label
            }
        guard !scene.markers.isEmpty else { return }
        let marks = CGMutablePath()
        let wash = panel.text.copy(alpha: 0.07) ?? panel.minor
        for (index, item) in scene.markers.enumerated() where item.range.overlaps(visible) {
            let next = index + 1 < scene.markers.count ? x(scene.markers[index + 1].outputTime) : bounds.maxX + 10
            let mark = TimelineMarkerStrip(start: x(item.outputTime), end: x(item.outputEnd), rightLimit: next)
            if item.id == scene.selectedMarkerID { fill(mark.caps, panel.zoomLine) }
            else { marks.addPath(mark.glyph(filled: false)) }
            guard let title = item.rangeLabel else { continue }
            rect(mark.band.intersection(bounds), wash, 0)
            let area = mark.textRect(width: labels.width(title, panel.font, panel.body),
                                     visible: 0...bounds.width)
            guard !area.isEmpty else { continue }
            text(title, x: area.minX, mid: area.midY, width: area.width, font: panel.font, color: panel.body)
        }
        fill(marks, panel.muted)
    }

    var primaryBand: CGRect {
        let layout = scene.layout
        return CGRect(x: 0, y: layout.primaryTop + EditorTimelineClipGeometry.pictureInset, width: bounds.width, height: layout.primaryHeight - 2 * EditorTimelineClipGeometry.pictureInset)
    }

    private func primary() {
        let layout = scene.layout
        let y = primaryBand.minY
        let height = primaryBand.height
        let filmHeight = EditorTimelineClipGeometry.filmHeight(height, hasWaveform: scene.waveform != nil, scale: drawingScale)
        let segments = scene.segments
        let buffer = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width, duration: layout.duration,
            visibleRange: max(0, -origin)...max(0, -origin, min(width, bounds.width - origin)))
        let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: segments, timeRange: buffer, startTime: \.outputStart, endTime: \.outputEnd, retainingIndices: [])
        let overview = TimelinePictureOverview(segments: segments, visible: Array(indices), pointsPerSecond: scale,
                                               excluding: reflow.map { [$0.moving] } ?? [])
        let cuts = CGMutablePath()
        let compactPeaks = CGMutablePath()
        let slots = CGMutablePath()
        let highlighted = CGMutablePath()
        let frames = !layout.waveformOnly
        for band in overview.bands {
            let left = origin + band.start
            guard left < bounds.width, left + band.width > 0 else { continue }
            let rect = CGRect(x: left, y: y, width: band.width, height: height)
            self.rect(rect, panel.base, EditorTimelineClipGeometry.corner)
            if frames {
                for tile in band.tiles {
                    let box = CGRect(x: left + tile.start, y: y, width: tile.width, height: filmHeight)
                    film(index: tile.index, frame: box, leading: tile.start == 0,
                         trailing: tile.index == band.tiles.last?.index)
                }
            }
            for cut in band.cuts where left + cut >= 0 && left + cut <= bounds.width {
                cuts.addRect(CGRect(x: left + cut - 0.4, y: y, width: 0.8, height: 6))
            }
        }
        for i in indices {
            let segment = segments[i]
            let left = x(segment.outputStart), right = x(segment.outputEnd)
            guard left < bounds.width, right > 0 else { continue }
            let box = CGRect(x: left, y: y, width: max(1, right - left), height: height)
            if segment.id == reflow?.moving {
                rect(box.insetBy(dx: min(1, box.width / 4), dy: 0), panel.focus, 7)
                continue
            }
            // The overview already draws these as one band. Batch its
            // waveform above the shared film instead of allocating empty
            // groups behind the band for hundreds of cuts.
            let compact = overview.compact.contains(segment.id)
            if !compact { place(.primarySegment(segment.id), at: box.origin) }
            defer { if !compact { finishGroup() } }
            if let reflow, scene.waveform != nil,
               let peaks = reflow.peaks(for: segment, frame: box, viewport: bounds,
                                        envelope: scene.currentEnvelope, scale: scale, expanded: !frames) {
                if compact { compactPeaks.addPath(peaks) } else { fill(peaks, panel.sound) }
            }
            let selected = reflow == nil && scene.primarySelection.contains(segment.id)
            if waveform != nil {
                let clip = TimelineWaveformSlot(id: segment.id, x: left, width: max(right - left, 1),
                                                sourceOffset: 0, selected: selected)
                (selected ? highlighted : slots).addPath(clip.mask(height: height, origin: left, expanded: !frames).cgPath)
            }
            let face = EditorTimelineClipGeometry.face(box)
            if selected {
                outline(box, radius: min(EditorTimelineClipGeometry.corner, face.width / 3), film: true,
                        primary: true, handles: !compact || scene.primarySelection.count == 1)
            }
            if compact {
                if selected {
                    let area = frames ? EditorTimelineClipGeometry.waveformBand(in: face) : face
                    if !frames || scene.waveform != nil { rect(area, panel.focus, 0) }
                }
                continue
            }
            rect(face, selected ? panel.focus : panel.base, EditorTimelineClipGeometry.corner)
            if frames {
                film(index: i, frame: CGRect(x: face.minX, y: y, width: face.width, height: filmHeight),
                     leading: true, trailing: true)
            }
            if box.width >= TimelineFilmBadge.durationThreshold { badges(index: i, frame: box) }
        }
        fill(compactPeaks, panel.sound)
        fill(cuts, panel.cut)
        waveform?.show(in: CGRect(x: 0, y: y, width: bounds.width, height: height), slots: slots,
                       highlighted: highlighted, origin: origin, width: width, expanded: !frames,
                       color: panel.sound, inverse: panel.inverse)
    }

    private func badges(index: Int, frame: CGRect) {
        let segment = scene.segments[index]
        if frame.width >= TimelineFilmBadge.nameThreshold, titles[index] == nil { titles[index] = scene.label(index) }
        let d = segment.outputDuration
        if lengths[d] == nil { lengths[d] = scene.length(d) }
        badges(frame: frame, start: max(0, frame.minX), waveformOnly: scene.layout.waveformOnly,
               segment: segment, name: titles[index], length: lengths[d])
    }

    private func film(index: Int, frame: CGRect, leading: Bool, trailing: Bool) {
        let segment = scene.segments[index]
        let input = segment.media.flatMap { scene.inputs[$0.timelinePicturePath] }
        drawFilm(segment: segment, input: input, session: scene.media, frame: frame,
                 leading: leading, trailing: trailing, roundedBottom: scene.waveform == nil)
    }

    private func tracks() {
        let range = visible
        let compactCues = CompactCues()
        let zoomLines = CGMutablePath()
        let contours = CGMutablePath()
        for track in scene.layout.tracks {
            let inset = TimelineRowMetrics.inset(for: track.rowHeight)
            let h = track.rowHeight - 2 * inset
            let y = track.top + inset
            switch track.kind {
            case .post:
                for (rowIndex, row) in track.rows.enumerated() {
                    for index in row.candidates(in: range, retaining: []) {
                        let clip = row[index]
                        let left = x(clip.timing.startTime)
                        let w = max(3, clip.timing.duration * scale)
                        let frame = CGRect(x: left, y: y + CGFloat(rowIndex) * track.rowHeight, width: w, height: h)
                        let identity = clip.kind.selection(id: clip.id)
                        let selected = reflow == nil && scene.active.contains(identity)
                        place(identity, at: frame.origin)
                        let marks = reflow == nil ? compactCues : CompactCues()
                        drawPost(clip, frame: frame, scale: scale, selected: selected,
                                 inputs: scene.inputs, compactCues: marks)
                        if reflow != nil { draw(marks) }
                        finishGroup()
                    }
                }
            case .zoom:
                let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
                    in: scene.zoom, timeRange: range, startTime: \.startTime, endTime: \.endTime, retainingIndices: [])
                for i in indices {
                    let z = scene.zoom[i]
                    let frame = CGRect(x: x(z.startTime), y: y, width: max(14, (z.endTime - z.startTime) * scale), height: h)
                    place(.zoom(z.id), at: frame.origin)
                    let lines = reflow == nil ? zoomLines : CGMutablePath()
                    focus(frame: frame, segment: z, profile: scene.profiles[z.id],
                          selected: reflow == nil && scene.active.contains(.zoom(z.id)), lines: lines)
                    if reflow != nil { strokeZoom(lines) }
                    finishGroup()
                }
            case .screenMotion, .cameraMotion:
                let camera = track.kind == .cameraMotion
                let clips = camera ? scene.camera : scene.screen
                for (index, clip) in clips.enumerated() where clip.timing.endTime >= range.lowerBound && clip.timing.startTime <= range.upperBound {
                    let identity: EditorSelection = camera ? .cameraMotion(clip.id) : .screenMotion(clip.id)
                    let lines = reflow == nil ? contours : CGMutablePath()
                    let frame = CGRect(x: x(clip.timing.startTime), y: y, width: max(7, clip.timing.duration * scale), height: h)
                    place(identity, at: frame.origin)
                    motion(frame: frame, selected: reflow == nil && scene.active.contains(identity),
                           title: clip.trackLabel(index: index),
                           kind: camera ? .video : .cube, contours: lines)
                    if reflow != nil { fill(lines, panel.curve) }
                    finishGroup()
                }
            }
        }
        draw(compactCues)
        strokeZoom(zoomLines)
        fill(contours, panel.curve)
    }

    private func strokeZoom(_ path: CGPath) {
        guard !path.isEmpty else { return }
        fill(path.copy(strokingWithWidth: 1.25, lineCap: .round, lineJoin: .round, miterLimit: 2), panel.zoomLine)
    }
}
