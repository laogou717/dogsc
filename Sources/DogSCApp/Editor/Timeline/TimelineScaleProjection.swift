import AppKit
import RecorderCore
import SwiftUI

/// The scroll view keeps its real size and scroll position while the user
/// scales. A viewport-sized layer tree draws from the edit's time coordinates
/// without repeatedly laying out controls, hit areas or accessibility views.
@MainActor
final class TimelineScaleProjection: TimelineFilmView {
    private let scene: TimelineScaleScene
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

    init(scene: TimelineScaleScene) {
        self.scene = scene
        super.init(frame: .zero)
        if scene.layout.tracks.contains(where: { if case .post(.audio) = $0.kind { true } else { false } }) {
            Task { @MainActor [weak self] in
                let audio = await TimelineAudioWaveformCache.shared.cached()
                guard let self, !audio.isEmpty, self.superview != nil else { return }
                self.audio = audio
                self.redraw()
            }
        }
        if let layer, let request = scene.waveform, !request.channels.isEmpty {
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

    private func redraw() {
        guard width > 0 else { return }
        drawLayers {
            ruler()
            primary()
            tracks()
        }
    }

    private func ruler() {
        let h = scene.layout.ruler
        for band in scene.bands where band.end > visible.lowerBound && band.start < visible.upperBound {
            let left = max(0, x(band.start))
            let right = min(bounds.width, x(band.end))
            let color = band.hue == .primary ? panel.accent : panel.body
            rect(CGRect(x: left, y: h - 2, width: max(2, right - left), height: 2), color, 0)
        }
        let duration = scene.layout.duration
        let layers = EditorTimelineRulerPresentation.scaleLayers(duration: duration, width: width)
        let step = layers.max { $0.opacity < $1.opacity }?.majorStep
        let left = max(0, -origin - 96)
        let range = left...max(left, min(width, bounds.width - origin + 80))
        for level in layers where level.opacity > 0.001 {
            let major = CGMutablePath(), minor = CGMutablePath()
            let ticks = EditorTimelineRulerPresentation.visibleTicks(
                majorStep: level.majorStep, duration: duration, width: width, visibleRange: range, guardBand: 0)
            for tick in ticks {
                let px = x(tick.time)
                (tick.isMajor ? major : minor).addRect(
                    CGRect(x: px, y: h - (tick.isMajor ? 12 : 7), width: 1, height: tick.isMajor ? 10 : 5))
                if tick.isMajor, level.majorStep == step {
                    if rulerLabels[tick.time] == nil { rulerLabels[tick.time] = EditorRulerTicks.label(tick.time) }
                    let label = rulerLabels[tick.time] ?? ""
                    let clearance = TimelinePlayheadGeometry.knobSize.width / 2 + 4
                    var start = px + (tick.time == 0 ? clearance : 4)
                    if origin + width - start < 80 {
                        let w = labels.width(label, panel.time, panel.muted)
                        start = min(start, origin + width - clearance - w)
                    }
                    text(label, x: start + 0.5, mid: 13, width: 90, font: panel.time, color: panel.muted)
                }
            }
            fill(major, panel.major, opacity: level.opacity)
            fill(minor, panel.minor, opacity: level.opacity)
        }
        let marks = CGMutablePath()
        for time in scene.markers where visible.contains(time) {
            marks.addPath(TimelineRecordingBookmarkShape().path(in: CGRect(x: x(time) - 4, y: h - 16, width: 8, height: 10)).cgPath)
        }
        fill(marks, panel.body)
    }

    private func primary() {
        let layout = scene.layout
        let y = layout.primaryTop + 6
        let height = layout.primaryHeight - 12
        let fraction = scene.waveform == nil ? 0 : EditorTimelineClipGeometry.waveformBandFraction
        let filmHeight = height * (1 - fraction)
        let segments = scene.segments
        let buffer = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width, duration: layout.duration,
            visibleRange: max(0, -origin)...max(0, -origin, min(width, bounds.width - origin)))
        let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: segments, timeRange: buffer, startTime: \.outputStart, endTime: \.outputEnd, retainingIndices: [])
        let overview = TimelinePictureOverview(segments: segments, visible: Array(indices), pointsPerSecond: scale)
        let cuts = CGMutablePath()
        let slots = CGMutablePath()
        let frames = !layout.waveformOnly
        for band in overview.bands {
            let left = origin + band.start
            guard left < bounds.width, left + band.width > 0 else { continue }
            let rect = CGRect(x: left, y: y, width: band.width, height: height)
            self.rect(rect, panel.base, 8)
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
            if waveform != nil {
                let clip = TimelineWaveformSlot(id: segment.id, x: left, width: max(right - left, 1), sourceOffset: 0)
                slots.addPath(clip.mask(height: height, origin: left).cgPath)
            }
            let selected = scene.primarySelection.contains(segment.id)
            if selected { outline(box, radius: min(8, box.width / 4)) }
            if overview.compact.contains(segment.id) { continue }
            rect(box, selected ? panel.focus : panel.base, 8)
            if frames {
                film(index: i, frame: CGRect(x: left, y: y, width: box.width, height: filmHeight),
                     leading: true, trailing: true)
            }
            if box.width >= 58 { badges(index: i, frame: box) }
        }
        fill(cuts, panel.cut)
        waveform?.show(in: CGRect(x: 0, y: y, width: bounds.width, height: height), slots: slots,
                       origin: origin, width: width, expanded: !frames, color: panel.sound)
    }

    private func badges(index: Int, frame: CGRect) {
        let segment = scene.segments[index]
        if frame.width >= 116, titles[index] == nil { titles[index] = scene.label(index) }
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
        let compactCues = CGMutablePath()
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
                        let selected = scene.active.contains(clip.kind.selection(id: clip.id))
                        drawPost(clip, frame: frame, scale: scale, selected: selected,
                                 inputs: scene.inputs, compactCues: compactCues)
                    }
                }
            case .zoom:
                let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
                    in: scene.zoom, timeRange: range, startTime: \.startTime, endTime: \.endTime, retainingIndices: [])
                for i in indices {
                    let z = scene.zoom[i]
                    let frame = CGRect(x: x(z.startTime), y: y, width: max(14, (z.endTime - z.startTime) * scale), height: h)
                    focus(frame: frame, segment: z, profile: scene.profiles[z.id],
                          selected: scene.active.contains(.zoom(z.id)), lines: zoomLines)
                }
            case .screenMotion, .cameraMotion:
                let camera = track.kind == .cameraMotion
                let clips = camera ? scene.camera : scene.screen
                for (index, clip) in clips.enumerated() where clip.timing.endTime >= range.lowerBound && clip.timing.startTime <= range.upperBound {
                    motion(frame: CGRect(x: x(clip.timing.startTime), y: y, width: max(7, clip.timing.duration * scale), height: h),
                           selected: scene.active.contains(camera ? .cameraMotion(clip.id) : .screenMotion(clip.id)),
                           title: String(format: appLocalized(camera ? "运镜 %lld" : "3D %lld"), Int64(index + 1)),
                           kind: camera ? .motion : .cube, contours: contours)
                }
            }
        }
        fill(compactCues, panel.dot)
        fill(zoomLines.copy(strokingWithWidth: 1.25, lineCap: .round, lineJoin: .round, miterLimit: 2), panel.zoomLine)
        fill(contours, panel.curve)
    }
}
