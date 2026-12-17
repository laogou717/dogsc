import AppKit
import CoreText

/// A label keeps its natural size during a scale gesture. Reusing the same
/// text image across layers avoids laying out and rasterizing an entire row of
/// captions for every fractional change to a clip's width. The cache is scoped
/// to the timeline document and renewed on appearance or display scale changes.
@MainActor
final class TimelineScaleText {
    private struct Key: Hashable {
        let text: String
        let font: ObjectIdentifier
        let color: ObjectIdentifier
    }

    private struct Line {
        let value: CTLine
        let width: CGFloat
        let height: CGFloat
        let baseline: CGFloat
    }

    private struct Bitmap: Hashable {
        let line: Key
        let width: Int
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var lines: [Key: Line] = [:]
    private var images: [Bitmap: CGImage] = [:]
    private var cost = 0
    private let scale: CGFloat

    init(scale: CGFloat) { self.scale = max(1, scale) }

    func width(_ text: String, _ font: NSFont, _ color: CGColor) -> CGFloat {
        line(for: key(text, font, color), font, color).width
    }

    func display(_ text: String, at x: CGFloat, mid: CGFloat, width: CGFloat,
                 font: NSFont, color: CGColor, in layer: CALayer) {
        let key = key(text, font, color)
        let line = line(for: key, font, color)
        let available = min(width, 2048)
        // Quantize only truncated strings. A few points between changes in
        // available space almost never fit another complete character.
        let w = line.width <= available ? line.width : floor(available / 4) * 4
        let bounds = CGRect(x: (x * scale).rounded() / scale,
                            y: ((mid - line.height * 0.5) * scale).rounded() / scale,
                            width: w, height: line.height)
        let slot = Bitmap(line: key, width: Int(w))
        if let existing = images[slot] {
            layer.frame = bounds
            layer.contents = existing
            return
        }

        let display: CTLine
        if w < line.width {
            let token = self.line(for: self.key("…", font, color), font, color)
            guard let truncated = CTLineCreateTruncatedLine(line.value, w, .end, token.value) else {
                layer.contents = nil
                return
            }
            display = truncated
        } else { display = line.value }
        guard w > 0, let context = CGContext(
            data: nil, width: Int(ceil(w * scale)), height: Int(ceil(line.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            layer.contents = nil
            return
        }
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: 0, y: line.baseline)
        CTLineDraw(display, context)
        let image = context.makeImage()
        layer.frame = bounds
        layer.contents = image
        if let image {
            // A long uninterrupted pan across a project can visit thousands
            // of different captions. Bound retained pixels independently of count.
            if cost >= 12 * 1024 * 1024 {
                images.removeAll(keepingCapacity: true)
                cost = 0
            }
            images[slot] = image
            cost += image.bytesPerRow * image.height
        }
    }

    private func key(_ text: String, _ font: NSFont, _ color: CGColor) -> Key {
        // Ink owns the fonts and resolved colours for the lifetime of the cache.
        Key(text: text, font: ObjectIdentifier(font), color: ObjectIdentifier(color))
    }

    private func line(for key: Key, _ font: NSFont, _ color: CGColor) -> Line {
        if let cached = lines[key] { return cached }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let string = String(key.text.prefix(512)).replacingOccurrences(of: "\n", with: " ")
        let value = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        let width = ceil(CTLineGetTypographicBounds(value, nil, nil, nil))
        let line = Line(value: value, width: width, height: ceil(font.ascender - font.descender) + 2,
                        baseline: ceil(-font.descender) + 1)
        if lines.count >= 2048 { lines.removeAll(keepingCapacity: true) }
        lines[key] = line
        return line
    }
}
