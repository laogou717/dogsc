import CoreGraphics
import CoreText
import Foundation
import RecorderCore

/// Native, seekable drawing for the shelf, monitor, thumbnails and export.
/// All artwork is composed locally. No web view, display timer or movie asset.
struct InkRenderer {
    let c: CGContext
    let g: InkGeometry
    let t: Double
    var w: Double { g.width }
    var h: Double { g.height }
    var pen: StickerInk { g.pen }
    var ink: CGColor { Self.rgb(g.design.ink.rgb24) }
    var white: CGColor { Self.rgb(0xffffff) }
    var black: CGColor { Self.rgb(0x20222b) }
    var paper: CGColor { Self.rgb(0xfffbf0) }
    var gold: CGColor { Self.rgb(0xffd237) }
    var label: CGColor {
        let p = g.design.ink.components
        return p.red * 0.213 + p.green * 0.715 + p.blue * 0.072 > 0.66 ? black : white
    }

    static func rgb(_ rgb: UInt32, _ opacity: Double = 1) -> CGColor {
        let p = HexColor(rgb24: rgb).components
        return CGColor(red: p.red, green: p.green, blue: p.blue, alpha: opacity)
    }

    struct Raster {
        let image: CGImage
        /// Includes the fraction of a point added when rounding to whole pixels.
        let size: CGSize
    }

    static func image(_ geometry: InkGeometry, progress: Double, pixelsPerPoint: Double) -> CGImage? {
        raster(geometry, progress: progress, pixelsPerPoint: pixelsPerPoint)?.image
    }

    static func raster(_ geometry: InkGeometry, progress: Double, pixelsPerPoint: Double) -> Raster? {
        guard progress.isFinite, pixelsPerPoint.isFinite, pixelsPerPoint > 0 else { return nil }
        let t = min(1, max(0, progress))
        let size = geometry.paintSize(t)
        let scale = min(pixelsPerPoint, 8192 / max(size.width, size.height),
                        sqrt(12_000_000 / (size.width * size.height)))
        let width = max(2, Int(ceil(size.width * scale)))
        let height = max(2, Int(ceil(size.height * scale)))
        // A narrow frame may gain almost a whole pixel across its short
        // side. Scaling the long side by that same rounding error crops
        // both ends. Fit on both axes and account for the transparent sliver
        // when placing the raster in the monitor and the final composition.
        let ratio = min(Double(width) / size.width, Double(height) / size.height)
        let extent = CGSize(width: Double(width) / ratio, height: Double(height) / ratio)
        // Only retain the final pose. Animated samples are immediately
        // disposable, independent of clip count, frame rate and duration.
        let cache = InkPosterCache.shared
        let key = t == 1 ? InkPosterKey(geometry, width: width, height: height) : nil
        if let key, let hit = cache.images.object(forKey: key) { return Raster(image: hit, size: extent) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: Double(width) / 2, y: Double(height) / 2)
        ctx.scaleBy(x: geometry.design.mirrored ? -ratio : ratio, y: -ratio)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        if t > 0 {
            InkRenderer(c: ctx, g: geometry, t: t).paint()
        }
        guard let result = ctx.makeImage() else { return nil }
        if let key { cache.images.setObject(result, forKey: key, cost: result.bytesPerRow * height) }
        return Raster(image: result, size: extent)
    }

    static func thumbnail(_ design: StickerDesign, width: Double, pixels: Int, progress: Double = 1) -> CGImage? {
        guard let geometry = InkGeometry(design, width: width) else { return nil }
        let size = geometry.paintSize(progress)
        return image(geometry, progress: progress, pixelsPerPoint: Double(pixels) / max(size.width, size.height))
    }

    func paint() {
        switch g.kind {
        case .arrow, .loopArrow: arrow()
        case .underline: underline()
        case .focus: focus()
        case .encircle: encircle()
        case .marker: marker()
        case .pointer: pointer()
        case .steps: steps()
        case .bubble: bubble()
        }
    }

    func phase(_ start: Double, _ end: Double) -> Double { min(1, max(0, (t - start) / (end - start))) }
    func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }
    func ease(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    func pulse(_ start: Double, _ end: Double) -> Double { sin(.pi * phase(start, end)) }
    func spring(_ x: Double, _ frequency: Double = 10.6, _ damp: Double = 6.9) -> Double {
        guard x < 1 else { return 1 }
        return 1 - exp(-damp * x) * (cos(frequency * x) + damp / frequency * sin(frequency * x))
    }

    func state(_ changes: () -> Void) {
        c.saveGState()
        changes()
        c.restoreGState()
    }

    func pivot(_ p: CGPoint = .zero, scale: Double, angle: Double = 0, yScale: Double? = nil) {
        c.translateBy(x: p.x, y: p.y)
        c.rotate(by: angle)
        c.scaleBy(x: max(scale, 0.0001), y: max(yScale ?? scale, 0.0001))
        c.translateBy(x: -p.x, y: -p.y)
    }

    func tint(_ color: CGColor, _ amount: Double, alpha: Double = 1) -> CGColor {
        let rgb = color.components ?? [0, 0, 0, 1]
        func channel(_ n: Int) -> Double {
            let x = rgb[rgb.count < 3 ? 0 : n]
            return amount > 0 ? x + (1 - x) * amount : x * (1 + amount)
        }
        return CGColor(red: channel(0), green: channel(1), blue: channel(2), alpha: alpha)
    }

    func path(_ points: [CGPoint], closed: Bool = false) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        if closed { path.closeSubpath() }
        return path
    }

    func draw(_ path: CGPath, fill: CGColor? = nil, line: CGColor? = nil, width: Double = 0) {
        guard fill != nil || line != nil else { return }
        c.addPath(path)
        if let fill { c.setFillColor(fill) }
        if let line { c.setStrokeColor(line); c.setLineWidth(width) }
        c.drawPath(using: fill != nil ? (line != nil ? .fillStroke : .fill) : .stroke)
    }

    func stroke(_ points: [CGPoint], _ color: CGColor, _ width: Double, _ fraction: Double = 1) {
        let shown = InkCurve.partial(points, fraction)
        guard shown.count > 1, width > 0 else { return }
        draw(path(shown), line: color, width: width)
    }

    func circle(_ p: CGPoint, _ radius: Double, fill: CGColor? = nil, line: CGColor? = nil, width: Double = 0) {
        guard radius > 0 else { return }
        draw(CGPath(ellipseIn: .init(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2),
                    transform: nil), fill: fill, line: line, width: width)
    }

    func text(_ string: String, at center: CGPoint, size: Double, limit: Double, color: CGColor) {
        guard size > 0.1, !string.isEmpty else { return }
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]))
        let box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let factor = min(1, limit / max(box.width, 1))
        state {
            c.translateBy(x: center.x, y: center.y)
            c.scaleBy(x: factor, y: -factor)
            c.textMatrix = .identity
            c.textPosition = CGPoint(x: -box.midX, y: -box.midY)
            CTLineDraw(line, c)
        }
    }
}

private final class InkPosterKey: NSObject {
    let design: StickerDesign
    let span: Double
    let width: Int
    let height: Int

    init(_ g: InkGeometry, width: Int, height: Int) {
        design = g.design
        span = g.width
        self.width = width
        self.height = height
    }
    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(design); hasher.combine(span); hasher.combine(width); hasher.combine(height)
        return hasher.finalize()
    }
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? InkPosterKey else { return false }
        return span == other.span && width == other.width && height == other.height && design == other.design
    }
}

/// NSCache is thread safe. Values are immutable and costed by decoded bytes.
private final class InkPosterCache: @unchecked Sendable {
    static let shared = InkPosterCache()
    let images = NSCache<InkPosterKey, CGImage>()
    private init() {
        images.totalCostLimit = 48 * 1024 * 1024
        images.countLimit = 96
    }
}
