import AppKit
import RecorderCore
import SwiftUI

/// Presentation shared by the live zoom and the resting timeline. All geometry
/// is in the view's local points. A single row owns pointer and keyboard input.
@MainActor
class TimelineDrawingView: NSView {
    private(set) var panel: Ink!
    private let cells = ScalePool<CALayer>(depth: 1)
    let pictures = ScalePool<CALayer>(depth: 2)
    private let shapes = ScalePool<CAShapeLayer>(depth: 3)
    private let tags = ScalePool<CALayer>(depth: 4)
    private let names = ScalePool<CALayer>(depth: 5)
    private(set) var labels = TimelineScaleText(scale: 2)
    private let icons = ScalePool<CAShapeLayer>(depth: 5)
    private let outlines = ScalePool<CALayer>(depth: 6)
    private struct GlyphKey: Hashable {
        let kind: TimelineGlyph.Kind
        let size: CGFloat
    }
    private var scales = [Double: String]()
    private var glyphs = [GlyphKey: CGPath]()
    private var overlayPictures = [EditorMediaFileVersion: TimelineScalePictures]()
    func clearPosters() { overlayPictures.removeAll(keepingCapacity: true) }
    var audio = [EditorMediaFileVersion: EditorTimelineWaveformData]()
    override var isFlipped: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    struct Lettering {
        let appearance: NSAppearance.Name?
        let scale: CGFloat
        let ink: Ink
        let text: TimelineScaleText
    }

    private var lettering: Lettering?
    var drawingScale: CGFloat { lettering?.scale ?? window?.backingScaleFactor ?? 2 }

    private func prepareText() {
        let name = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        let density = window?.backingScaleFactor ?? 2
        if let lettering, lettering.appearance == name, lettering.scale == density { return }
        let document = enclosingScrollView?.documentView as? NativeTimelineDocument
        let resolved: Lettering
        if let cached = document?.lettering, cached.appearance == name, cached.scale == density {
            resolved = cached
        } else {
            var ink: Ink!
            effectiveAppearance.performAsCurrentDrawingAppearance { ink = Ink() }
            resolved = Lettering(appearance: name, scale: density, ink: ink, text: TimelineScaleText(scale: density))
            document?.lettering = resolved
        }
        lettering = resolved
        panel = resolved.ink
        labels = resolved.text
    }

    /// Artwork stays in viewport coordinates. Only displaced neighbours get a
    /// shared parent so every part of the clip travels together on the GPU.
    func groupLayers(in parent: CALayer?) {
        let root = parent ?? layer
        cells.root = root
        pictures.root = root
        shapes.root = root
        tags.root = root
        names.root = root
        icons.root = root
        outlines.root = root
    }

    func drawLayers(_ update: () -> Void) {
        guard let layer else { return }
        prepareText()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cells.begin(layer)
        pictures.begin(layer)
        shapes.begin(layer)
        tags.begin(layer)
        names.begin(layer)
        icons.begin(layer)
        outlines.begin(layer)
        update()
        cells.end()
        pictures.end()
        shapes.end()
        tags.end()
        names.end()
        icons.end()
        outlines.end()
        CATransaction.commit()
    }

    final class Ink {
        let base = NSColor(EditorTimelineHue.primary.clipFill(.idle)).cgColor
        let subtitle = NSColor(EditorTimelineHue.subtitle.clipFill(.idle)).cgColor
        let focus = NSColor(EditorTimelineHue.primary.clipFill(.selected)).cgColor
        let plate = Dictionary(uniqueKeysWithValues: EditorTimelineHue.allCases.map { ($0, NSColor($0.plate).cgColor) })
        let effect = NSColor(EditorTimelineHue.zoom.plate).cgColor
        let inverse = NSColor(EditorTheme.onAccentFill).cgColor
        let inverseRim = NSColor(EditorTheme.onAccentFill.opacity(0.94)).cgColor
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
        let badge = NSColor.black.withAlphaComponent(TimelineFilmBadge.opacity).cgColor
        let swatchEdge = NSColor.white.withAlphaComponent(TimelineFilmBadge.opacity).cgColor
        let white = NSColor.white.cgColor
        let sound = NSColor(EditorTheme.secondaryText).cgColor
        let time = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let zoom = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let cue = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let filmTitle = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let soundTitle = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let length = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    }

    func rect(_ frame: CGRect, _ color: CGColor, _ radius: CGFloat, tag: Bool = false, stroke: CGColor? = nil) {
        let box = (tag ? tags : cells).next()
        box.frame = frame
        box.backgroundColor = color
        if tag {
            // Tag layers can be shared between source swatches and label backgrounds.
            box.borderWidth = stroke == nil ? 0 : 1
            box.borderColor = stroke
        }
        box.cornerRadius = min(radius, frame.width * 0.5, frame.height * 0.5)
    }

    /// Match the seated SwiftUI controls without resizing or tinting any
    /// film tiles. Every piece uses pooled layers during live zoom.
    func outline(_ frame: CGRect, radius: CGFloat, film: Bool = false, primary: Bool = false,
                 handles: Bool = true) {
        let face = EditorTimelineClipGeometry.face(frame)
        func mark(_ rect: CGRect, radius: CGFloat, fill: CGColor? = nil,
                  edge: CGColor? = nil, width: CGFloat = 0) {
            let box = outlines.next()
            box.frame = rect
            box.backgroundColor = fill
            box.borderWidth = min(width, rect.width / 2)
            box.borderColor = edge
            box.cornerCurve = .continuous
            box.cornerRadius = min(radius, rect.width / 2, rect.height / 2)
        }
        if film {
            mark(face, radius: radius, edge: panel.accent, width: TimelineTrimGrip.rim)
            if face.width > 8 {
                let inset = TimelineTrimGrip.rim
                mark(face.insetBy(dx: inset, dy: inset), radius: max(0, radius - inset),
                     edge: panel.inverseRim, width: TimelineTrimGrip.inner)
            }
        }
        guard handles else { return }
        let inside = frame.width >= TimelineTrimGrip.minimumInsideWidth
        let w = TimelineTrimGrip.outsideWidth
        let h = inside ? TimelineTrimGrip.bodyHeight(face.height)
            : TimelineTrimGrip.outsideHeight(face.height, primary: primary)
        let line = TimelineTrimGrip.lineWidth
        let length = TimelineTrimGrip.markHeight(h)
        for x in [inside ? face.minX : face.minX - w, inside ? face.maxX - w : face.maxX] {
            let strip = CGRect(x: x, y: face.midY - h * 0.5, width: w, height: h)
            mark(strip, radius: w / 2, fill: panel.accent, edge: panel.inverseRim,
                 width: film || !inside ? TimelineTrimGrip.border : 0)
            mark(CGRect(x: strip.midX - line / 2, y: strip.midY - length / 2, width: line, height: length),
                 radius: line / 2, fill: panel.inverse)
        }
    }

    func fill(_ path: CGPath, _ color: CGColor, opacity: Double = 1) {
        guard !path.isEmpty else { return }
        let shape = shapes.next()
        shape.frame = bounds
        shape.fillColor = color
        shape.opacity = Float(opacity)
        shape.path = path
    }

    func text(_ value: String, x: CGFloat, mid: CGFloat, width: CGFloat,
                      font: NSFont, color: CGColor, opacity: Double = 1) {
        guard width >= 5 else { return }
        let label = names.next()
        labels.display(value, at: x, mid: mid, width: width, font: font, color: color, in: label)
        label.opacity = Float(opacity)
    }

    func glyph(_ kind: TimelineGlyph.Kind, x: CGFloat, mid: CGFloat, size: CGFloat, color: CGColor) {
        let key = GlyphKey(kind: kind, size: size)
        if glyphs[key] == nil, let source = TimelineGlyph.paths[kind] {
            glyphs[key] = source.applying(CGAffineTransform(scaleX: size / 24, y: size / 24)).cgPath
        }
        let layer = icons.next()
        layer.frame = CGRect(x: x, y: mid - size / 2, width: size, height: size)
        layer.path = glyphs[key]
        layer.strokeColor = color
        layer.fillColor = nil
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.lineWidth = TimelineGlyph.stroke(for: size)
    }

    // At fit-to-window scale hundreds of captions can be narrower than
    // one character. Keep every cut, but draw their bodies together. During
    // a reorder each independently moving group still owns its own paths.
    final class CompactCues {
        var plates = [EditorTimelineHue: CGMutablePath]()
        let marks = CGMutablePath()
    }

    func draw(_ cues: CompactCues) {
        for (hue, path) in cues.plates { fill(path, panel.plate[hue] ?? panel.base) }
        fill(cues.marks, panel.dot)
    }

    func drawPost(_ clip: TimelineOverlayClip, frame: CGRect, scale: CGFloat, selected: Bool,
                  inputs: [String: EditorMediaInput], compactCues: CompactCues,
                  viewport: ClosedRange<CGFloat>? = nil) {
        let face = EditorTimelineClipGeometry.face(frame)
        let live = viewport ?? (0...bounds.width)
        let crosses = frame.minX < live.upperBound && live.lowerBound < frame.maxX
        let anchor = max(crosses ? live.lowerBound : 0, frame.minX)
        let available = min(crosses ? live.upperBound : bounds.width, frame.maxX) - anchor
        let radius = min(EditorTimelineClipGeometry.corner, face.width / 2)
        let hue = clip.hue
        let label = selected ? panel.inverse : panel.text
        let source = available >= 14 ? clip.sourcePath.flatMap { inputs[$0] } : nil
        let film = clip.isFilm && source != nil
        if !selected && frame.width < 14 {
            if compactCues.plates[hue] == nil { compactCues.plates[hue] = CGMutablePath() }
            compactCues.plates[hue]?.addRoundedRect(in: face, cornerWidth: radius, cornerHeight: radius)
        } else {
            rect(face, selected ? panel.focus : (panel.plate[hue] ?? panel.base), radius)
        }
        if selected { outline(frame, radius: radius, film: film) }
        guard available > 0 else { return }
        if let source, film {
            drawOverlayFilm(clip, input: source, frame: face, leading: anchor, width: available)
            return
        }
        if clip.kind == .audio, let source {
            sound(for: clip, input: source, frame: frame, leading: anchor,
                  width: available, scale: scale, selected: selected)
            if available >= TimelineSoundBand.titleThreshold {
                text(clip.title, x: anchor + TimelineSoundBand.inset,
                     mid: frame.minY + TimelineSoundBand.labelHeight * 0.5,
                     width: available - 2 * TimelineSoundBand.inset, font: panel.soundTitle, color: label)
            }
            return
        }
        if available >= 42 {
            var indent: CGFloat = selected ? 11 : 10
            if clip.kind != .subtitle, available >= (clip.isTitle ? 60 : 96) {
                glyph(hue.glyph, x: anchor + indent, mid: frame.midY, size: 13, color: label)
                indent += 18
            }
            text(clip.title, x: anchor + indent, mid: frame.midY, width: available - indent - 10,
                 font: panel.cue, color: label)
        } else if available >= 16 {
            if clip.kind == .subtitle {
                text(String(clip.title.prefix(1)), x: anchor + available / 2 - 5.5, mid: frame.midY,
                     width: 14, font: panel.font, color: label)
            } else {
                glyph(hue.glyph, x: anchor + available / 2 - 6, mid: frame.midY, size: 12, color: label)
            }
        } else {
            let dot = CGRect(x: frame.midX - 0.875, y: frame.midY - 5, width: 1.75, height: 10)
            if selected { rect(dot, panel.inverse, 0.875, tag: true) }
            else { compactCues.marks.addRoundedRect(in: dot, cornerWidth: 0.875, cornerHeight: 0.875) }
        }
    }

    // Retain only local silhouettes, never project-sized images. A zoom
    // moves the same columns to fractional x positions many times before a
    // new column appears. Keep cache keys independent of the viewport.
    private var contours = [TimelineAudioClipWaveform.Contour: CGPath]()

    private func sound(for clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect,
                       leading: CGFloat, width: CGFloat, scale: CGFloat, selected: Bool) {
        guard let data = audio[input.version], scale > 0 else { return }
        var part = clip
        part.sourceStart += (leading - frame.minX) / scale * clip.playbackRate
        part.timing.duration = width / scale
        let peaks = TimelineAudioClipWaveform(input: input, clip: part, ink: .clear)
        let area = TimelineSoundBand.waveRect(in: CGRect(x: leading, y: frame.minY, width: width, height: frame.height))
        guard let slice = peaks.contour(in: area.size, data: data) else { return }
        let color = selected ? panel.inverse : panel.sound
        // A long, detailed clip seldom repeats in a single viewport. Skip
        // the cache to keep it under 96 × 256 peak pairs per drawing view.
        guard slice.key.count <= 256 else {
            fill(TimelineAudioClipWaveform.path(for: slice.key, width: slice.width, data: data, origin: area.origin), color)
            return
        }
        let shape: CGPath
        if let cached = contours[slice.key] {
            shape = cached
        } else {
            shape = TimelineAudioClipWaveform.path(for: slice.key, width: 1, data: data)
            if contours.count >= 96 { contours.removeAll(keepingCapacity: true) }
            contours[slice.key] = shape
        }
        var position = CGAffineTransform(a: slice.width, b: 0, c: 0, d: 1, tx: area.minX, ty: area.minY)
        if let placed = shape.copy(using: &position) {
            fill(placed, color)
        }
    }

    /// Sample the same grid as the individual filmstrip. This path is
    /// synchronous during a pinch, so only use frames already in memory.
    private func drawOverlayFilm(_ clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect,
                                 leading: CGFloat, width: CGFloat) {
        guard frame.width > 0, frame.height > 0 else { return }
        if overlayPictures[input.version] == nil {
            let frames = TimelineInsertedPictures.shared.samples(version: input.version, media: clip.filmSource(input))
            overlayPictures[input.version] = .init(size: nil, frames: frames)
        }
        let start = max(0, -frame.minX)
        let end = min(frame.width, bounds.width - frame.minX)
        let plan = InsertedFilmstripLayout(size: frame.size, viewport: start...max(start, end))
        let duration = clip.timing.duration * clip.playbackRate
        for i in plan.visible {
            let time = clip.sourceStart + (Double(i) + 0.5) * duration / Double(plan.count)
            guard let picture = overlayPictures[input.version]?.nearest(
                Int64(time * 600), start: clip.sourceStart, duration: duration, still: false) else { continue }
            let tile = pictures.next()
            let x = (frame.minX + CGFloat(i) * plan.tile) * 2
            let left = x.rounded() * 0.5
            let right = (x + plan.tile * 2).rounded() * 0.5
            tile.frame = CGRect(x: left, y: frame.minY, width: max(0.5, right - left), height: frame.height)
            if (tile.contents as? NSObject) !== picture.value { tile.contents = picture.value }
            tile.contentsGravity = .resizeAspectFill
            tile.masksToBounds = true
            var corners: CACornerMask = []
            if i == 0 { corners.formUnion([.layerMinXMinYCorner, .layerMinXMaxYCorner]) }
            if i == plan.count - 1 { corners.formUnion([.layerMaxXMinYCorner, .layerMaxXMaxYCorner]) }
            tile.maskedCorners = corners
            tile.cornerRadius = corners.isEmpty ? 0 : min(EditorTimelineClipGeometry.corner, tile.frame.width / 2)
        }
        guard width >= TimelineFilmBadge.durationThreshold else { return }
        let length = TimelineFilmBadge.duration(clip.timing.duration)
        let lengthWidth = labels.width(length, panel.filmTitle, panel.white) + 2 * TimelineFilmBadge.padding
        let height = TimelineFilmBadge.height
        let top = frame.minY + min(TimelineFilmBadge.inset, max(0, (frame.height - height) / 2))
        func badge(_ title: String, x: CGFloat, width: CGFloat) {
            rect(CGRect(x: x, y: top, width: width, height: height), panel.badge, 5, tag: true)
            text(title, x: x + TimelineFilmBadge.padding, mid: top + height / 2,
                 width: width - 2 * TimelineFilmBadge.padding, font: panel.filmTitle, color: panel.white)
        }
        let right = leading + width - TimelineFilmBadge.inset - lengthWidth
        badge(length, x: right, width: lengthWidth)
        if width >= TimelineFilmBadge.nameThreshold {
            let start = leading + TimelineFilmBadge.inset
            let ideal = labels.width(clip.title, panel.filmTitle, panel.white) + 2 * TimelineFilmBadge.padding
            badge(clip.title, x: start, width: min(ideal, max(0, right - start - 6)))
        }
    }

    func focus(frame: CGRect, segment: TimelineZoomSegment, profile: TimelineZoomProfile?,
               selected: Bool, lines: CGMutablePath, viewport: ClosedRange<CGFloat>? = nil) {
        let ink = selected ? panel.inverse : panel.text
        rect(EditorTimelineClipGeometry.face(frame), selected ? panel.focus : panel.effect, 6)
        if selected { outline(frame, radius: 6) }
        guard let profile else { return }
        let window = viewport ?? (0...bounds.width)
        let crosses = frame.minX < window.upperBound && window.lowerBound < frame.maxX
        let start = crosses ? max(window.lowerBound, frame.minX) : frame.minX
        let width = crosses ? min(window.upperBound, frame.maxX) - start : frame.width
        let extended = segment.target == .overlayVideo && width > 152
        let diagram = TimelineZoomDiagram(width: width, extended: extended, selected: selected)
        let box = CGRect(x: start, y: frame.minY, width: width, height: frame.height)
        let curve = diagram.path(in: box, profile: profile)
        if selected {
            fill(curve.copy(strokingWithWidth: 1.25, lineCap: .round, lineJoin: .round, miterLimit: 2),
                 panel.inverse, opacity: 0.88)
        } else {
            lines.addPath(curve)
        }
        guard diagram.showLabel else { return }
        if scales[segment.scale] == nil {
            if scales.count >= 256 { scales.removeAll(keepingCapacity: true) }
            scales[segment.scale] = EditorSliderValueFormat.compact(segment.scale, unit: "×", digits: 2)
        }
        guard let title = scales[segment.scale] else { return }
        var x = start + diagram.inset
        if diagram.showIcon {
            glyph(.zoom, x: x, mid: frame.midY, size: 12, color: ink)
            x += 16
        }
        text(extended ? title + " · " + appLocalized("叠加视频") : title,
             x: x, mid: frame.midY, width: diagram.labelWidth - (diagram.showIcon ? 16 : 0),
             font: panel.zoom, color: ink)
    }

    func motion(frame: CGRect, selected: Bool, title: String, kind: TimelineGlyph.Kind,
                contours: CGMutablePath, viewport: ClosedRange<CGFloat>? = nil) {
        let radius = min(frame.width / 2, 6)
        let ink = selected ? panel.inverse : panel.text
        rect(EditorTimelineClipGeometry.face(frame), selected ? panel.focus : panel.effect, radius)
        if selected { outline(frame, radius: radius) }
        if kind == .video {
            let left = max(viewport?.lowerBound ?? 0, frame.minX)
            let visible = min(frame.maxX, viewport?.upperBound ?? bounds.width) - left
            let offset: CGFloat = selected ? 11 : 10
            if visible >= 28 {
                glyph(kind, x: left + offset, mid: frame.midY, size: 13, color: ink)
                if visible >= 60 {
                    text(title, x: left + offset + 18, mid: frame.midY, width: visible - offset * 2 - 18,
                         font: panel.cue, color: ink)
                }
            }
            return
        }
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
        if selected { fill(line, panel.inverse, opacity: 0.64) }
        else { contours.addPath(line) }
        let window = viewport ?? (0...bounds.width)
        let crosses = frame.minX < window.upperBound && window.lowerBound < frame.maxX
        let start = crosses ? max(window.lowerBound, frame.minX) : frame.minX
        let visibleWidth = crosses ? min(window.upperBound, frame.maxX) - start : frame.width
        guard visibleWidth > 68 else { return }
        var x = start + (selected ? 21 : 17)
        let showIcon = visibleWidth > 96
        let w = labels.width(title, panel.zoom, panel.text) + (showIcon ? 16 : 0)
        let badge = CGRect(x: x - 4, y: frame.midY - 8, width: min(w + 8, frame.maxX - x), height: 16)
        rect(badge, selected ? panel.focus : panel.effect, 4, tag: true)
        if showIcon {
            glyph(kind, x: x, mid: frame.midY, size: 12, color: ink)
            x += 16
        }
        text(title, x: x, mid: frame.midY, width: min(128, frame.maxX - x), font: panel.zoom, color: ink)
    }

}

/// Each pool is local to one drawing view. Layers are reused at their
/// natural resolution and never stretch an old snapshot of the timeline.
@MainActor
final class ScalePool<L: CALayer> {
    let depth: CGFloat
    fileprivate var root: CALayer?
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
            values.append(item)
        }
        let item = values[count]
        if item.superlayer !== root { root?.addSublayer(item) }
        if count >= lastCount { item.isHidden = false }
        count += 1
        return item
    }
    func end() {
        if count < lastCount {
            for i in count..<lastCount {
                values[i].isHidden = true
                // A previously dense row should not pin inactive thumbnails.
                if values[i].contents != nil { values[i].contents = nil }
            }
        }
        root = nil
    }
}
