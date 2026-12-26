import CoreImage
import CoreText
import Foundation
import RecorderCore

/// The typing icon loops through a bounded set of poses. The timeline
/// supplies the phase so scrubbing, preview and export share every pose.
enum KeyboardHintRasterizer {
    private final class Cache: @unchecked Sendable {
        let images = NSCache<NSString, CIImage>()
        init() { images.countLimit = 64; images.totalCostLimit = 48 * 1_024 * 1_024 }
    }
    private static let cache = Cache()

    static func image(for hint: FrameKeyboardHint, canvas: CGRect, subtitle: FrameSubtitleScene?) -> CIImage? {
        guard hint.opacity > 0, canvas.width > 0, canvas.height > 0 else { return nil }
        let baseHeight = min(canvas.height * 0.074, canvas.width * 0.094)
        let height = max(10, min(480, (baseHeight * hint.style.scale).rounded()))
        let pose = Int(hint.typingPhase * 30)
        let fill = Int((hint.style.backgroundOpacity * 255).rounded())
        let title = hint.activity.shortcut ?? appLocalized("正在输入")
        let key = "\(hint.activity.rawValue)-\(title)-\(Int(height))-\(pose)-\(fill)" as NSString
        let image: CIImage
        if let hit = cache.images.object(forKey: key) {
            image = hit
        } else {
            guard let bitmap = raster(hint.activity, title: title, height: height, pose: pose, fill: fill) else { return nil }
            image = CIImage(cgImage: bitmap)
            cache.images.setObject(image, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
        }
        let right = canvas.maxX - canvas.width * 0.04
        var top = canvas.maxY - canvas.height * 0.05
        let x = right - image.extent.width
        if let subtitle, let box = SubtitleRasterizer.boxRect(for: subtitle, canvasSize: canvas.size) {
            // Caption layout is top-down. Core Image placement is bottom-up.
            let caption = CGRect(x: canvas.minX + box.minX, y: canvas.maxY - box.maxY,
                                 width: box.width, height: box.height)
            let rest = CGRect(x: x, y: top - height, width: image.extent.width, height: height)
            if caption.insetBy(dx: -height * 0.22, dy: -height * 0.3).intersects(rest) {
                top = max(canvas.minY + 1.1 * height, caption.minY - height * 0.3)
            }
        }
        let offset = 1 - CGFloat(hint.visibility)
        let scale = 1 - 0.06 * offset
        let origin = CGPoint(x: x.rounded() + offset * (0.44 * height + image.extent.width * 0.03),
                             y: (top - height).rounded() + 0.03 * height * offset)
        return image.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y)
            .scaledBy(x: scale, y: scale))
    }

    private static func raster(_ activity: KeyboardActivity, title: String, height: CGFloat, pose: Int, fill: Int) -> CGImage? {
        let typing = activity == .typing
        let size = height * (typing ? 0.39 : 0.51)
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
        // The final key is separated from its modifiers by a small hairline.
        let symbols = title.split(separator: " ")
        let pieces = !typing && symbols.count > 1
            ? [symbols.dropLast().joined(separator: " "), String(symbols.last!)] : [title]
        let labels = pieces.map { text in
            let label = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(label)
            return (line, CTLineGetBoundsWithOptions(line, .useGlyphPathBounds))
        }
        let gap = height * 0.38
        let inset = height * 0.44
        let iconSpace = typing ? height * 0.84 : 0
        let content = labels.reduce(iconSpace) { $0 + $1.1.width } + (labels.count > 1 ? gap : 0)
        let width = ceil(max(height * 1.52, content + 2 * inset))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let stroke = max(0.8, height / 38)
        let plate = CGPath(roundedRect: rect.insetBy(dx: stroke / 2, dy: stroke / 2),
                           cornerWidth: height * 0.5, cornerHeight: height * 0.5, transform: nil)
        let alpha = CGFloat(fill) / 255
        ctx.setFillColor(red: 20 / 255, green: 25 / 255, blue: 34 / 255, alpha: alpha)
        ctx.setStrokeColor(gray: 1, alpha: 0.48 * min(1, alpha / KeyboardHintStyle.defaultBackgroundOpacity))
        ctx.setLineWidth(stroke)
        ctx.addPath(plate)
        ctx.drawPath(using: .fillStroke)
        var x = (width - content) * 0.5
        if typing {
            ctx.saveGState()
            drawTyping(in: ctx, pose: pose, rect: CGRect(x: x, y: 0, width: height * 0.66, height: height))
            ctx.restoreGState()
            x += iconSpace
        }
        for (index, label) in labels.enumerated() {
            if index > 0 {
                ctx.setFillColor(gray: 1, alpha: 0.33)
                ctx.fill(CGRect(x: x + gap * 0.5 - stroke * 0.5, y: height * 0.225, width: stroke, height: height * 0.55))
                x += gap
            }
            let (line, bounds) = label
            ctx.textPosition = CGPoint(x: x - bounds.minX, y: rect.midY - bounds.midY)
            CTLineDraw(line, ctx)
            x += bounds.width
        }
        return ctx.makeImage()
    }

    /// Use the editor's keyboard silhouette at every export size. The
    /// fallback Unicode keycap is tiny and varies across system fonts.
    private static func drawTyping(in ctx: CGContext, pose: Int, rect: CGRect) {
        let unit = rect.height / 24
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: unit, y: unit)
        ctx.translateBy(x: 9, y: 0)
        ctx.setStrokeColor(gray: 1, alpha: 1)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.addPath(CGPath(roundedRect: .init(x: -17, y: -5.5, width: 16, height: 11),
                           cornerWidth: 2.3, cornerHeight: 2.3, transform: nil))
        ctx.strokePath()
        // Only the keys move. Keep the outline, text and plate steady.
        let phase = CGFloat(pose) / 30
        for index in 0..<4 {
            let x = -14.1 + CGFloat(index) * 3.4
            let wave = max(0, cos((phase - CGFloat(index) / 5) * 2 * .pi))
            let press = wave * wave
            let radius = 0.92 + 0.24 * press
            ctx.setFillColor(gray: 1, alpha: 0.59 + 0.41 * press)
            ctx.fillEllipse(in: .init(x: x - radius, y: 2.18 - 1.45 * press - radius,
                                      width: 2 * radius, height: 2 * radius))
        }
        let space = max(0, cos((phase - 0.8) * 2 * .pi))
        let y = -1.9 - 0.76 * space * space
        ctx.move(to: .init(x: -13, y: y))
        ctx.addLine(to: .init(x: -5, y: y))
        ctx.strokePath()
    }
}
