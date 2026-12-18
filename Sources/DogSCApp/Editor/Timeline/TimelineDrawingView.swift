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
    private struct Poster {
        let version: EditorMediaFileVersion
        let start: Double
        let frame: CGImage?
    }
    private var overlayPictures = [UUID: Poster]()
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

    struct Ink {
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
        let badge = NSColor.black.withAlphaComponent(TimelineFilmBadge.opacity).cgColor
        let swatchEdge = NSColor.white.withAlphaComponent(TimelineFilmBadge.opacity).cgColor
        let white = NSColor.white.cgColor
        let sound = NSColor(EditorTimelineHue.primary.solid.opacity(0.86)).cgColor
        let time = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let zoom = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let cue = NSFont.systemFont(ofSize: 12, weight: .medium)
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

    func outline(_ frame: CGRect, radius: CGFloat) {
        let box = outlines.next()
        box.frame = frame
        box.borderWidth = min(2, frame.width / 2)
        box.borderColor = panel.accent
        box.cornerRadius = radius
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
        layer.lineWidth = max(1, 1.8 * size / 24)
    }

    func drawPost(_ clip: TimelineOverlayClip, frame: CGRect, scale: CGFloat, selected: Bool,
                  inputs: [String: EditorMediaInput], compactCues: CGMutablePath,
                  viewport: ClosedRange<CGFloat>? = nil) {
        let subtitle = clip.kind == .subtitle
        let w = frame.width
        let left = viewport?.lowerBound ?? 0
        let right = viewport?.upperBound ?? bounds.width
        let crosses = frame.minX < right && left < frame.maxX
        let radius = min(6, w / 2)
        rect(frame.insetBy(dx: 0.75, dy: 0), selected ? panel.focus : (subtitle ? panel.subtitle : panel.base), radius)
        if selected { outline(frame, radius: radius) }
        let anchor = max(crosses ? left : 0, frame.minX)
        let available = min(crosses ? right : bounds.width, frame.maxX) - anchor
        let audio = clip.kind == .audio
        let input = available >= (audio ? 14 : 112)
            ? clip.sourcePath.flatMap { inputs[$0] } : nil
        if audio, let input, self.audio[input.version] != nil {
            sound(for: clip, input: input, frame: frame, leading: anchor, width: available, scale: scale)
            if available < 82 { return }
        }
        let kind = EditorTimelineHue.forKind(clip.kind, isEffect: clip.isEffect).glyph
        if available >= (audio ? 82 : 42) {
            var indent: CGFloat = audio ? 12 : 7
            if audio {
                let length = labels.width(clip.title, panel.cue, panel.text)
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
                if overlay(for: clip, input: input, frame: frame, leading: anchor) {
                    indent = 44
                } else {
                    glyph(kind, x: anchor + indent, mid: frame.midY, size: 13, color: panel.text)
                    indent += 18
                }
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

    private func sound(for clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect,
                       leading: CGFloat, width: CGFloat, scale: CGFloat) {
        guard let data = audio[input.version], scale > 0 else { return }
        var part = clip
        part.sourceStart += (leading - frame.minX) / scale * clip.playbackRate
        part.timing.duration = width / scale
        let peaks = TimelineAudioClipWaveform(input: input, clip: part, ink: .clear)
        let size = CGSize(width: width - 6, height: frame.height - 6)
        let path = peaks.bars(in: size, data: data, origin: CGPoint(x: leading + 3, y: frame.minY + 3))
        fill(path, panel.text, opacity: width >= 82 ? 0.66 : 0.8)
    }

    private func overlay(for clip: TimelineOverlayClip, input: EditorMediaInput, frame: CGRect, leading: CGFloat) -> Bool {
        if overlayPictures[clip.id]?.version != input.version || overlayPictures[clip.id]?.start != clip.sourceStart {
            let path = input.url.path
            let source = InsertedMedia(path: path, fileDuration: clip.timing.duration,
                                       name: clip.title, imagePath: clip.kind == .sticker ? path : nil)
            let images = TimelineInsertedPictures.shared.samples(version: input.version, media: source)
            let time = clip.sourceStart * 600
            let image = images.min { abs(Double($0.key) - time) < abs(Double($1.key) - time) }?.value
            overlayPictures[clip.id] = Poster(version: input.version, start: clip.sourceStart, frame: image)
        }
        guard let image = overlayPictures[clip.id]?.frame else { return false }
        let tile = pictures.next()
        tile.frame = CGRect(x: leading + 1, y: frame.minY, width: 38, height: frame.height)
        tile.contents = image
        tile.contentsGravity = .resizeAspectFill
        tile.masksToBounds = true
        tile.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        tile.cornerRadius = 5
        return true
    }

    func focus(frame: CGRect, segment: TimelineZoomSegment, profile: TimelineZoomProfile?,
               selected: Bool, lines: CGMutablePath, viewport: ClosedRange<CGFloat>? = nil) {
        rect(frame.insetBy(dx: 0.75, dy: 0), selected ? panel.focus : panel.base, 6)
        if selected { outline(frame, radius: 6) }
        guard let profile else { return }
        let window = viewport ?? (0...bounds.width)
        let crosses = frame.minX < window.upperBound && window.lowerBound < frame.maxX
        let start = crosses ? max(window.lowerBound, frame.minX) : frame.minX
        let width = crosses ? min(window.upperBound, frame.maxX) - start : frame.width
        let extended = segment.target == .overlayVideo && width > 152
        let diagram = TimelineZoomDiagram(width: width, extended: extended, selected: selected)
        let box = CGRect(x: start, y: frame.minY, width: width, height: frame.height)
        lines.addPath(diagram.path(in: box, profile: profile))
        guard diagram.showLabel else { return }
        if scales[segment.scale] == nil {
            if scales.count >= 256 { scales.removeAll(keepingCapacity: true) }
            scales[segment.scale] = EditorSliderValueFormat.compact(segment.scale, unit: "×", digits: 2)
        }
        guard let title = scales[segment.scale] else { return }
        var x = start + diagram.inset
        if diagram.showIcon {
            glyph(.zoom, x: x, mid: frame.midY, size: 12, color: panel.text)
            x += 16
        }
        text(extended ? title + " · " + appLocalized("叠加视频") : title,
             x: x, mid: frame.midY, width: diagram.labelWidth - (diagram.showIcon ? 16 : 0),
             font: panel.zoom, color: panel.text)
    }

    func motion(frame: CGRect, selected: Bool, title: String, kind: TimelineGlyph.Kind,
                contours: CGMutablePath, viewport: ClosedRange<CGFloat>? = nil) {
        let radius = min(frame.width / 2, 6)
        rect(frame.insetBy(dx: 0.75, dy: 0), selected ? panel.focus : panel.base, radius)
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
        let window = viewport ?? (0...bounds.width)
        let crosses = frame.minX < window.upperBound && window.lowerBound < frame.maxX
        let start = crosses ? max(window.lowerBound, frame.minX) : frame.minX
        let visibleWidth = crosses ? min(window.upperBound, frame.maxX) - start : frame.width
        guard visibleWidth > 68 else { return }
        var x = start + (selected ? 21 : 17)
        let showIcon = visibleWidth > 96
        let w = labels.width(title, panel.zoom, panel.text) + (showIcon ? 16 : 0)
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
