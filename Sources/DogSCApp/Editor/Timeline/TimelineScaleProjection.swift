import AppKit
import RecorderCore
import SwiftUI

/// The scroll view keeps its real size and scroll position while the user
/// scales. A viewport-sized layer tree draws from the edit's time coordinates
/// without repeatedly laying out controls, hit areas or accessibility views.
@MainActor
final class TimelineScaleProjection: NSView {
    private let scene: TimelineScaleScene
    private var width: CGFloat = 0
    private var origin: CGFloat = 0
    private var scale: CGFloat { width / scene.layout.duration }
    private var visible: ClosedRange<Double> {
        let start = max(0, -origin / scale)
        return start...max(start, min(scene.layout.duration, (bounds.width - origin) / scale))
    }
    private func x(_ time: Double) -> CGFloat { origin + time * scale }
    private var panel: Ink!
    private let cells = ScalePool<CALayer>(depth: 1)
    private let pictures = ScalePool<CALayer>(depth: 2)
    private let shapes = ScalePool<CAShapeLayer>(depth: 3)
    private let tags = ScalePool<CALayer>(depth: 4)
    private let names = ScalePool<CATextLayer>(depth: 5)
    private let icons = ScalePool<CAShapeLayer>(depth: 5)
    private let outlines = ScalePool<CALayer>(depth: 6)
    private var recorded = [UUID: TimelineScalePictures]()
    private var inserted = [UUID: TimelineScalePictures]()
    private var titles = [Int: (String, Color?)]()
    private var lengths = [Double: String]()
    private var rulerLabels = [Double: String]()
    private var scales = [Double: String]()
    private var titlesForMotion = [String: CGFloat]()
    private var overlayPictures = [UUID: CGImage]()
    private var audio = [EditorMediaFileVersion: EditorTimelineWaveformData]()
    private var waveform: TimelineScaleWaveform?
    override var isFlipped: Bool { true }

    init(scene: TimelineScaleScene) {
        self.scene = scene
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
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
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(viewport: CGRect, mediaWidth: CGFloat, origin: CGFloat) {
        guard mediaWidth.isFinite, mediaWidth > 0, viewport.width > 0, viewport.height > 0,
              viewport != frame || mediaWidth != width || self.origin != origin else { return }
        width = mediaWidth
        self.origin = origin
        if frame != viewport { frame = viewport }
        if panel == nil { effectiveAppearance.performAsCurrentDrawingAppearance { panel = Ink() } }
        redraw()
    }

    private func redraw() {
        guard width > 0, let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cells.begin(layer)
        pictures.begin(layer)
        shapes.begin(layer)
        tags.begin(layer)
        names.begin(layer)
        icons.begin(layer)
        outlines.begin(layer)
        ruler()
        primary()
        tracks()
        cells.end()
        pictures.end()
        shapes.end()
        tags.end()
        names.end()
        icons.end()
        outlines.end()
        CATransaction.commit()
    }

    private struct Ink {
        let base = NSColor(EditorTimelineHue.primary.clipFill(.idle)).cgColor
        let subtitle = NSColor(EditorTimelineHue.subtitle.clipFill(.idle)).cgColor
        let focus = NSColor(EditorTimelineHue.primary.clipFill(.selected)).cgColor
        let accent = NSColor(EditorTheme.accent).cgColor
        let text = NSColor(EditorTheme.primaryText).cgColor
        let body = NSColor(EditorTheme.bodyText).cgColor
        let secondary = NSColor(EditorTheme.secondaryText).cgColor
        let muted = NSColor(EditorTheme.tertiaryText).cgColor
        let raised = NSColor(EditorTheme.panelRaised).cgColor
        let dot = NSColor(EditorTheme.bodyText.opacity(0.52)).cgColor
        let curve = NSColor(EditorTheme.bodyText.opacity(0.42)).cgColor
        let zoomLine = NSColor(EditorTheme.bodyText.opacity(0.62)).cgColor
        let major = NSColor(EditorTheme.chrome(0.20)).cgColor
        let minor = NSColor(EditorTheme.chrome(0.09)).cgColor
        let cut = NSColor(EditorTheme.panelSurface.opacity(0.90)).cgColor
        let badge = NSColor.black.withAlphaComponent(0.55).cgColor
        let white = NSColor.white.cgColor
        let sound = NSColor(EditorTimelineHue.primary.solid.opacity(0.86)).cgColor
        let time = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let zoom = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let cue = NSFont.systemFont(ofSize: 12, weight: .medium)
        let length = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    }

    private func rect(_ frame: CGRect, _ color: CGColor, _ radius: CGFloat, tag: Bool = false) {
        let box = (tag ? tags : cells).next()
        box.frame = frame
        box.backgroundColor = color
        box.cornerRadius = min(radius, frame.width * 0.5, frame.height * 0.5)
    }

    private func outline(_ frame: CGRect, radius: CGFloat) {
        let box = outlines.next()
        box.frame = frame
        box.borderWidth = min(2, frame.width / 2)
        box.borderColor = panel.accent
        box.cornerRadius = radius
    }

    private func fill(_ path: CGPath, _ color: CGColor, opacity: Double = 1) {
        guard !path.isEmpty else { return }
        let shape = shapes.next()
        shape.frame = bounds
        shape.fillColor = color
        shape.opacity = Float(opacity)
        shape.path = path
    }

    private func text(_ value: String, x: CGFloat, mid: CGFloat, width: CGFloat,
                      font: NSFont, color: CGColor, opacity: Double = 1) {
        guard width >= 5 else { return }
        let label = names.next()
        let height = ceil(font.ascender - font.descender) + 1
        label.frame = CGRect(x: x, y: (mid - height * 0.5).rounded(), width: width, height: height)
        if (label.string as? String) != value || label.fontSize != font.pointSize ||
            (label.foregroundColor != color) {
            label.font = font
            label.fontSize = font.pointSize
            label.string = value
            label.foregroundColor = color
            label.contentsScale = window?.backingScaleFactor ?? 2
            label.truncationMode = .end
        }
        label.opacity = Float(opacity)
    }

    private func glyph(_ kind: TimelineGlyph.Kind, x: CGFloat, mid: CGFloat, size: CGFloat, color: CGColor) {
        guard let path = TimelineGlyph.paths[kind] else { return }
        let layer = icons.next()
        layer.frame = CGRect(x: x, y: mid - size / 2, width: size, height: size)
        layer.path = path.applying(CGAffineTransform(scaleX: size / 24, y: size / 24)).cgPath
        layer.strokeColor = color
        layer.fillColor = nil
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.lineWidth = max(1, 1.8 * size / 24)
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
                        let w = (label as NSString).size(withAttributes: [.font: panel.time]).width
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
        let start = max(0, frame.minX)
        let header = frame.minY + 6
        let segment = scene.segments[index]
        if !scene.layout.waveformOnly && frame.maxX - start >= 116 {
            if titles[index] == nil { titles[index] = scene.label(index) }
            if let (title, tint) = titles[index] {
                let w = min(frame.maxX - start - 70,
                            (title as NSString).size(withAttributes: [.font: panel.font]).width + (tint == nil ? 31 : 43))
                rect(CGRect(x: start + 6, y: header, width: w, height: 19), panel.badge, 5, tag: true)
                let kind: TimelineGlyph.Kind = segment.media?.motionPath != nil ? .spark :
                    (segment.media?.imagePath != nil ? .picture : .video)
                glyph(kind, x: start + 12, mid: header + 9.5, size: 12, color: panel.white)
                if let tint {
                    rect(CGRect(x: start + 29, y: header + 6, width: 7, height: 7),
                         NSColor(tint).cgColor, 2.5, tag: true)
                }
                let indent: CGFloat = tint == nil ? 23 : 35
                text(title, x: start + 6 + indent, mid: header + 10, width: w - indent - 4,
                     font: panel.font, color: panel.white)
            }
        }
        if frame.maxX <= bounds.width + 70 {
            let d = segment.outputDuration
            if lengths[d] == nil { lengths[d] = scene.length(d) }
            let title = lengths[d] ?? ""
            let w = (title as NSString).size(withAttributes: [.font: panel.length]).width + 12
            let left = frame.maxX - w - 6
            rect(CGRect(x: left, y: header, width: w, height: 19),
                 scene.layout.waveformOnly ? panel.raised : panel.badge, 5, tag: true)
            text(title, x: left + 5, mid: header + 10, width: w - 8, font: panel.length,
                 color: scene.layout.waveformOnly ? panel.secondary : panel.white)
        }
    }

    private func film(index: Int, frame: CGRect, leading: Bool, trailing: Bool) {
        guard frame.maxX > 0, frame.minX < bounds.width, frame.height > 0 else { return }
        let segment = scene.segments[index]
        let viewport = max(0, -frame.minX)...min(frame.width, bounds.width - frame.minX)
        let samples: TimelineScalePictures
        let roundedBottom = scene.waveform == nil
        func draw(origin: CGFloat, width: CGFloat, time: Int64) {
            guard let image = samples.nearest(time, in: segment) else { return }
            let tile = pictures.next()
            let start = round((frame.minX + origin) * 2) / 2
            let end = round((frame.minX + origin + width) * 2) / 2
            tile.frame = CGRect(x: start, y: frame.minY, width: max(0.5, end - start), height: frame.height)
            if (tile.contents as? NSObject) !== image { tile.contents = image }
            tile.contentsGravity = .resizeAspectFill
            tile.masksToBounds = true
            var mask: CACornerMask = []
            if leading && origin == 0 {
                mask.insert(.layerMinXMinYCorner)
                if roundedBottom { mask.insert(.layerMinXMaxYCorner) }
            }
            if trailing && origin + width >= frame.width - 0.01 {
                mask.insert(.layerMaxXMinYCorner)
                if roundedBottom { mask.insert(.layerMaxXMaxYCorner) }
            }
            tile.cornerRadius = mask.isEmpty ? 0 : min(8, frame.width / 2)
            tile.maskedCorners = mask
        }
        if let media = segment.media {
            if inserted[segment.id] == nil, let input = scene.inputs[media.timelinePicturePath] {
                let frames = TimelineInsertedPictures.shared.samples(version: input.version, media: media)
                inserted[segment.id] = .init(size: nil, frames: frames)
            }
            guard let cache = inserted[segment.id] else { return }
            samples = cache
            let plan = InsertedFilmstripLayout(size: frame.size, viewport: viewport)
            for index in plan.visible {
                let fraction = (Double(index) + 0.5) / Double(plan.count)
                draw(origin: CGFloat(index) * plan.tile, width: plan.tile,
                     time: Int64((segment.sourceStart + segment.sourceDuration * fraction) * 600))
            }
        } else {
            let id = segment.sourceID
            if recorded[id] == nil {
                let frames = scene.media.filmstripCachedFrames(sourceID: id, sourceStart: 0,
                                                               sourceDuration: .greatestFiniteMagnitude)
                recorded[id] = .init(size: scene.media.sourceDisplaySize(for: id), frames: frames)
            }
            guard let cache = recorded[id] else { return }
            samples = cache
            let tiles = EditorTimelineFilmstrip.tiles(size: frame.size, sourceSize: cache.aspect,
                sourceStart: segment.sourceStart, sourceDuration: segment.sourceDuration, visibleRange: viewport)
            for tile in tiles { draw(origin: tile.origin, width: tile.width, time: tile.sample.timeValue) }
        }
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
            case .post(let lane):
                let subtitle = lane == .subtitles
                for (rowIndex, row) in track.rows.enumerated() {
                    for index in row.candidates(in: range, retaining: []) {
                        let clip = row[index]
                        let left = x(clip.timing.startTime)
                        let w = max(3, clip.timing.duration * scale)
                        let frame = CGRect(x: left, y: y + CGFloat(rowIndex) * track.rowHeight, width: w, height: h)
                        let selected = scene.active.contains(clip.kind.selection(id: clip.id))
                        let radius = min(6, w / 2)
                        rect(frame, selected ? panel.focus : (subtitle ? panel.subtitle : panel.base), radius)
                        if selected { outline(frame, radius: radius) }
                        let anchor = max(0, frame.minX)
                        let available = min(bounds.width, frame.maxX) - anchor
                        let audio = clip.kind == .audio
                        let input = available >= (audio ? 14 : 112)
                            ? clip.sourcePath.flatMap { scene.inputs[$0] } : nil
                        if audio, let input {
                            sound(for: clip, input: input, frame: frame, leading: anchor, width: available)
                            if available < 82 { continue }
                        }
                        let kind = EditorTimelineHue.forKind(clip.kind, isEffect: clip.isEffect).glyph
                        if available >= (audio ? 82 : 42) {
                            var indent: CGFloat = audio ? 12 : 7
                            if audio {
                                let length = (clip.title as NSString).size(withAttributes: [.font: panel.cue]).width
                                let symbol = available >= 96
                                let badge = CGRect(x: anchor + 7, y: frame.midY - 9,
                                                   width: min(available - 14, length + (symbol ? 28 : 10)), height: 18)
                                rect(badge, panel.raised, 4, tag: true)
                                rect(badge, selected ? panel.focus : panel.base, 4, tag: true)
                                if symbol {
                                    glyph(kind, x: anchor + indent, mid: frame.midY, size: 13, color: panel.text)
                                    indent += 18
                                }
                            } else if let input, clip.kind == .video || clip.kind == .sticker {
                                overlay(for: clip, input: input, frame: frame, leading: anchor)
                                indent = 44
                            } else if !subtitle && available >= 96 {
                                glyph(kind, x: anchor + indent, mid: frame.midY, size: 13, color: panel.text)
                                indent += 18
                            }
                            text(clip.title, x: anchor + indent, mid: frame.midY, width: available - indent - 7,
                                 font: panel.cue, color: panel.text)
                        } else if available >= 16 {
                            if subtitle {
                                text(String(clip.title.prefix(1)), x: anchor + available / 2 - 5.5, mid: frame.midY,
                                     width: 14, font: panel.font, color: panel.text)
                            } else {
                                glyph(kind, x: anchor + available / 2 - 6, mid: frame.midY, size: 12, color: panel.text)
                            }
                        } else {
                            compactCues.addRoundedRect(
                                in: CGRect(x: frame.midX - 0.875, y: frame.midY - 5, width: 1.75, height: 10),
                                cornerWidth: 0.875, cornerHeight: 0.875)
                        }
                    }
                }
            case .zoom:
                let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
                    in: scene.zoom, timeRange: range, startTime: \.startTime, endTime: \.endTime, retainingIndices: [])
                for i in indices {
                    let z = scene.zoom[i]
                    let frame = CGRect(x: x(z.startTime), y: y, width: max(14, (z.endTime - z.startTime) * scale), height: h)
                    if frame.width > 42, scales[z.scale] == nil {
                        scales[z.scale] = EditorSliderValueFormat.compact(z.scale, unit: "×", digits: 2)
                    }
                    focus(frame: frame, segment: z, lines: zoomLines)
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

    private func sound(for clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect,
                       leading: CGFloat, width: CGFloat) {
        guard let data = audio[input.version], scale > 0 else { return }
        var part = clip
        part.sourceStart += (leading - frame.minX) / scale * clip.playbackRate
        part.timing.duration = width / scale
        let peaks = TimelineAudioClipWaveform(input: input, clip: part, ink: .clear)
        let size = CGSize(width: width - 6, height: frame.height - 6)
        let path = peaks.bars(in: size, data: data).offsetBy(dx: leading + 3, dy: frame.minY + 3)
        fill(path.cgPath, panel.text, opacity: width >= 82 ? 0.66 : 0.8)
    }

    private func overlay(for clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect, leading: CGFloat) {
        if overlayPictures[clip.id] == nil {
            let path = input.url.path
            let source = InsertedMedia(path: path, fileDuration: clip.timing.duration,
                                       name: clip.title, imagePath: clip.kind == .sticker ? path : nil)
            let images = TimelineInsertedPictures.shared.samples(version: input.version, media: source)
            let time = clip.sourceStart * 600
            overlayPictures[clip.id] = images.min { abs(Double($0.key) - time) < abs(Double($1.key) - time) }?.value
        }
        guard let image = overlayPictures[clip.id] else { return }
        let tile = pictures.next()
        tile.frame = CGRect(x: leading + 1, y: frame.minY, width: 38, height: frame.height)
        tile.contents = image
        tile.contentsGravity = .resizeAspectFill
        tile.masksToBounds = true
        tile.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        tile.cornerRadius = 5
    }

    private func focus(frame: CGRect, segment: TimelineZoomSegment, lines: CGMutablePath) {
        let selected = scene.active.contains(.zoom(segment.id))
        rect(frame, selected ? panel.focus : panel.base, 6)
        if selected { outline(frame, radius: 6) }
        guard let profile = scene.profiles[segment.id] else { return }
        let start = max(0, frame.minX)
        let width = min(bounds.width, frame.maxX) - start
        let extended = segment.target == .overlayVideo && width > 152
        let diagram = TimelineZoomDiagram(width: width, extended: extended, selected: selected)
        let box = CGRect(x: start, y: frame.minY, width: width, height: frame.height)
        lines.addPath(diagram.path(in: box, profile: profile))
        guard diagram.showLabel, let title = scales[segment.scale] else { return }
        var x = start + diagram.inset
        if diagram.showIcon {
            glyph(.zoom, x: x, mid: frame.midY, size: 12, color: panel.text)
            x += 16
        }
        text(extended ? title + " · " + appLocalized("叠加视频") : title,
             x: x, mid: frame.midY, width: diagram.labelWidth - (diagram.showIcon ? 16 : 0),
             font: panel.zoom, color: panel.text)
    }

    private func motion(frame: CGRect, selected: Bool, title: String, kind: TimelineGlyph.Kind,
                        contours: CGMutablePath) {
        let radius = min(frame.width / 2, 6)
        rect(frame, selected ? panel.focus : panel.base, radius)
        if selected { outline(frame, radius: radius) }
        let padding: CGFloat = frame.width < 24 ? 2 : (selected ? 10 : 6)
        let r: CGFloat = frame.width < 25 ? 1.75 : 3.5
        let y = frame.midY
        let a = frame.minX + padding + r, b = frame.maxX - padding - r
        let line = CGMutablePath()
        for x in [a, b] {
            line.move(to: CGPoint(x: x - r, y: y))
            line.addLine(to: CGPoint(x: x, y: y - r))
            line.addLine(to: CGPoint(x: x + r, y: y))
            line.addLine(to: CGPoint(x: x, y: y + r))
            line.closeSubpath()
        }
        if b > a { line.addRect(CGRect(x: a, y: y - 0.5, width: b - a, height: 1)) }
        contours.addPath(line)
        let start = max(frame.minX, 0)
        let visibleWidth = min(frame.maxX, bounds.width) - start
        guard visibleWidth > 68 else { return }
        var x = start + (selected ? 21 : 17)
        let showIcon = visibleWidth > 96
        if titlesForMotion[title] == nil {
            titlesForMotion[title] = (title as NSString).size(withAttributes: [.font: panel.zoom]).width
        }
        let w = (titlesForMotion[title] ?? 0) + (showIcon ? 16 : 0)
        let badge = CGRect(x: x - 4, y: frame.midY - 8, width: min(w + 8, frame.maxX - x), height: 16)
        rect(badge, panel.raised, 4, tag: true)
        rect(badge, selected ? panel.focus : panel.base, 4, tag: true)
        if showIcon {
            glyph(kind, x: x, mid: frame.midY, size: 12, color: panel.text)
            x += 16
        }
        text(title, x: x, mid: frame.midY, width: min(128, frame.maxX - x), font: panel.zoom, color: panel.text)
    }
}

/// Each pool is local to one scale gesture. Layers are reused at their
/// natural resolution and never stretch an old snapshot of the timeline.
@MainActor
private final class ScalePool<L: CALayer> {
    let depth: CGFloat
    private var root: CALayer?
    private var values = [L]()
    private var count = 0
    private var lastCount = 0

    init(depth: CGFloat) { self.depth = depth }
    func begin(_ layer: CALayer) {
        root = layer
        lastCount = count
        count = 0
    }
    func next() -> L {
        if count == values.count {
            let item = L()
            item.zPosition = depth
            item.cornerCurve = .continuous
            root?.addSublayer(item)
            values.append(item)
        }
        let item = values[count]
        if count >= lastCount { item.isHidden = false }
        count += 1
        return item
    }
    func end() {
        if count < lastCount { for i in count..<lastCount { values[i].isHidden = true } }
        root = nil
    }
}
