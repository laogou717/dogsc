import AppKit
import CoreImage
import CoreText
import RecorderCore

/// Core Text subtitle raster shared by preview and export (EDT-054). The
/// box is cached by content and size; the entrance/exit is applied as a
/// transform per frame, so animation costs no re-raster (except typing).
enum SubtitleRasterizer {
    private final class Cache: @unchecked Sendable {
        let storage: NSCache<NSString, CIImage> = {
            let cache = NSCache<NSString, CIImage>()
            cache.countLimit = 96
            return cache
        }()
    }
    private static let cache = Cache()
    static let entranceDuration: TimeInterval = 0.28

    static func resolvedFont(_ style: SubtitleStyle, size: CGFloat) -> CTFont {
        // CoreText + immutable NSFontDescriptor (toll-free bridged CTFontDescriptor)
        // is thread-safe for preview renderQueue and export videoQueue without
        // touching the main-thread-only NSFontManager singleton.
        if let family = style.fontFamily, !family.isEmpty {
            let weightValue: CGFloat = style.bold ? 0.4 : 0.0
            let traits: [CFString: Any] = [
                kCTFontWeightTrait: weightValue,
                kCTFontSymbolicTrait: style.bold ? CTFontSymbolicTraits.traitBold.rawValue : 0,
            ]
            let attrs: [CFString: Any] = [
                kCTFontFamilyNameAttribute: family,
                kCTFontTraitsAttribute: traits,
            ]
            let descriptor = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
            let candidate = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            let resolvedFamily = CTFontCopyFamilyName(candidate) as String
            if resolvedFamily.caseInsensitiveCompare(family) == .orderedSame {
                return candidate
            }
            let base = CTFontCreateWithName(family as CFString, size, nil)
            if style.bold,
               let bold = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .traitBold, .traitBold) {
                return bold
            }
            return base
        }
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        var descriptor = CTFontCopyFontDescriptor(base) as NSFontDescriptor
        if style.bold {
            // Match the released app's `.semibold` bold weight for all built-in
            // system subtitle fonts rather than `.emphasizedSystem` (`.bold`).
            descriptor = descriptor.addingAttributes([
                .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold],
            ])
        }
        let design: NSFontDescriptor.SystemDesign? = switch style.font {
        case .system: nil
        case .rounded: .rounded
        case .serif: .serif
        case .mono: .monospaced
        }
        if let design, let styledDescriptor = descriptor.withDesign(design) {
            descriptor = styledDescriptor
        }
        return CTFontCreateWithFontDescriptor(descriptor as CTFontDescriptor, size, nil)
    }

    private static func font(_ style: SubtitleStyle, size: CGFloat) -> CTFont {
        resolvedFont(style, size: size)
    }

    /// Visual raster cache key excluding `bottomMargin` and `entrance` so
    /// vertical subtitle drags and entrance changes hit the cached bitmap 100%.
    private static func rasterKey(for subtitle: FrameSubtitleScene, visibleCharacters: Int?, canvasSize: CGSize) -> NSString {
        let s = subtitle.style
        return "\(subtitle.text)|\(subtitle.secondaryText ?? "")|\(s.font.rawValue)|\(s.fontFamily ?? "")|\(s.bold)|\(s.fontScale)|\(s.textColor.hexString)|\(s.backgroundOpacity)|\(Int(canvasSize.width.rounded()))x\(Int(canvasSize.height.rounded()))|\(visibleCharacters ?? -1)" as NSString
    }

    private final class SizeCache: @unchecked Sendable {
        let storage = NSCache<NSString, NSValue>()
        init() { storage.countLimit = 128 }
    }
    private static let sizeCache = SizeCache()

    /// Measures the subtitle box size using CoreText typographic bounds only,
    /// without allocating a CGContext or rasterizing a CGImage on the main thread.
    private static func measureBoxSize(for subtitle: FrameSubtitleScene, canvasSize: CGSize) -> CGSize {
        let style = subtitle.style
        let key = rasterKey(for: subtitle, visibleCharacters: nil, canvasSize: canvasSize)
        if let cached = sizeCache.storage.object(forKey: key) {
            return cached.sizeValue
        }
        let baseSize = max(canvasSize.height * CGFloat(style.fontScale), 8)
        let maxWidth = canvasSize.width * 0.9
        func lineWidth(_ text: String, size: CGFloat) -> CGFloat {
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font(style, size: size)
            ])
            return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attr), nil, nil, nil))
        }
        let secondaryText = subtitle.secondaryText.flatMap { $0.isEmpty ? nil : $0 }
        var primarySize = baseSize, secondarySize = baseSize * 0.72
        var primaryWidth = lineWidth(subtitle.text, size: primarySize)
        if primaryWidth > maxWidth, primaryWidth > 0 {
            primarySize *= maxWidth / primaryWidth
            primaryWidth = lineWidth(subtitle.text, size: primarySize)
        }
        var secondaryWidth: CGFloat = 0
        if let secondaryText {
            secondaryWidth = lineWidth(secondaryText, size: secondarySize)
            if secondaryWidth > maxWidth, secondaryWidth > 0 {
                secondarySize *= maxWidth / secondaryWidth
                secondaryWidth = lineWidth(secondaryText, size: secondarySize)
            }
        }
        let padding = baseSize * 0.45
        let primaryHeight = primarySize * 1.25
        let secondaryHeight = secondaryText == nil ? 0 : secondarySize * 1.3
        let gap = secondaryText == nil ? 0 : baseSize * 0.12
        let contentWidth = max(primaryWidth, secondaryWidth)
        let boxSize = CGSize(
            width: ceil(contentWidth + padding * 2),
            height: ceil(primaryHeight + gap + secondaryHeight + padding * 1.1)
        )
        sizeCache.storage.setObject(NSValue(size: boxSize), forKey: key)
        return boxSize
    }

    /// The unanimated box at its resting place (Core Image coordinates).
    /// Each language is exactly one line: a line too long for the frame is
    /// set smaller instead of wrapping into a tall block.
    private static func box(for subtitle: FrameSubtitleScene, visibleCharacters: Int?, canvasRect: CGRect) -> CIImage? {
        let style = subtitle.style
        let key = rasterKey(for: subtitle, visibleCharacters: visibleCharacters, canvasSize: canvasRect.size)
        let untranslated: CIImage
        if let cached = cache.storage.object(forKey: key) {
            untranslated = cached
        } else {
            let baseSize = max(canvasRect.height * CGFloat(style.fontScale), 8)
            let c = style.textColor.components
            let color = CGColor(red: c.red, green: c.green, blue: c.blue, alpha: 1)
            let clear = CGColor(gray: 0, alpha: 0)
            let maxWidth = canvasRect.width * 0.9

            func line(_ text: String, size: CGFloat, hiddenFrom: Int?) -> CTLine {
                let string = NSMutableAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font(style, size: size),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                ])
                if let hiddenFrom, hiddenFrom < string.length {
                    string.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), value: clear,
                                        range: NSRange(location: hiddenFrom, length: string.length - hiddenFrom))
                }
                return CTLineCreateWithAttributedString(string)
            }
            func width(_ line: CTLine) -> CGFloat { CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }

            let hiddenFrom = visibleCharacters.map { String(Array(subtitle.text).prefix($0)).utf16.count }
            let secondaryText = subtitle.secondaryText.flatMap { $0.isEmpty ? nil : $0 }
            var primarySize = baseSize, secondarySize = baseSize * 0.72
            var primary = line(subtitle.text, size: primarySize, hiddenFrom: hiddenFrom)
            var secondary = secondaryText.map { line($0, size: secondarySize, hiddenFrom: nil) }
            if width(primary) > maxWidth {
                primarySize *= maxWidth / width(primary)
                primary = line(subtitle.text, size: primarySize, hiddenFrom: hiddenFrom)
            }
            if let current = secondary, width(current) > maxWidth, let secondaryText {
                secondarySize *= maxWidth / width(current)
                secondary = line(secondaryText, size: secondarySize, hiddenFrom: nil)
            }

            let padding = baseSize * 0.45
            let primaryHeight = primarySize * 1.25, secondaryHeight = secondary == nil ? 0 : secondarySize * 1.3
            let gap = secondary == nil ? 0 : baseSize * 0.12
            let contentWidth = max(width(primary), secondary.map(width) ?? 0)
            let boxSize = CGSize(width: ceil(contentWidth + padding * 2),
                                 height: ceil(primaryHeight + gap + secondaryHeight + padding * 1.1))
            guard boxSize.width > 1, boxSize.height > 1,
                  let context = CGContext(
                    data: nil, width: Int(boxSize.width), height: Int(boxSize.height), bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            if style.backgroundOpacity > 0.001 {
                context.setFillColor(CGColor(gray: 0, alpha: CGFloat(style.backgroundOpacity)))
                context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: boxSize),
                                       cornerWidth: baseSize * 0.3, cornerHeight: baseSize * 0.3, transform: nil))
                context.fillPath()
            }
            // Core Graphics draws from the bottom: secondary line first.
            var baseline = padding * 0.55 + secondarySize * 0.32
            if let secondary {
                context.textPosition = CGPoint(x: (boxSize.width - width(secondary)) / 2, y: baseline)
                CTLineDraw(secondary, context)
                baseline += secondaryHeight + gap
            }
            context.textPosition = CGPoint(x: (boxSize.width - width(primary)) / 2,
                                           y: secondary == nil ? (boxSize.height - primarySize * 0.72) / 2 : baseline + primarySize * 0.08)
            CTLineDraw(primary, context)
            guard let cgImage = context.makeImage() else { return nil }
            untranslated = CIImage(cgImage: cgImage)
            cache.storage.setObject(untranslated, forKey: key)
            if visibleCharacters == nil {
                sizeCache.storage.setObject(NSValue(size: boxSize), forKey: key)
            }
        }
        let boxSize = untranslated.extent.size
        let x = canvasRect.midX - boxSize.width / 2
        let y = canvasRect.minY + canvasRect.height * CGFloat(style.bottomMargin)
        return untranslated.transformed(by: CGAffineTransform(translationX: x, y: y))
    }

    static func image(for subtitle: FrameSubtitleScene, canvasRect: CGRect) -> CIImage? {
        let style = subtitle.style
        let duration = entranceDuration
        let enter = min(subtitle.elapsed / duration, 1)
        let exit = min(subtitle.remaining / duration, 1)
        let eased = 1 - pow(1 - min(enter, exit), 3)
        var visible: Int?
        if style.entrance == .typewriter {
            let count = subtitle.text.count
            let typing = min(subtitle.elapsed / max(min(Double(count) * 0.045, 1.2), 0.01), 1)
            visible = typing < 1 ? Int(Double(count) * typing) : nil
        }
        guard let base = box(for: subtitle, visibleCharacters: visible, canvasRect: canvasRect) else { return nil }
        guard style.entrance != .none, style.entrance != .typewriter || exit < 1 else { return base }
        let opacity = style.entrance == .typewriter ? exit : eased
        var image = base
        let center = CGPoint(x: base.extent.midX, y: base.extent.midY)
        switch style.entrance {
        case .rise:
            image = image.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(1 - eased) * base.extent.height * 0.35))
        case .pop:
            let scale = 0.86 + 0.14 * CGFloat(eased)
            image = image.transformed(by: CGAffineTransform(translationX: -center.x, y: -center.y)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
        default: break
        }
        guard opacity < 0.999 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity))])
    }

    /// The resting box in top-left canvas points, for canvas hit-testing.
    static func boxRect(for subtitle: FrameSubtitleScene, canvasSize: CGSize) -> CGRect? {
        let boxSize = measureBoxSize(for: subtitle, canvasSize: canvasSize)
        guard boxSize.width > 1, boxSize.height > 1 else { return nil }
        let x = canvasSize.width / 2 - boxSize.width / 2
        let yBottom = canvasSize.height * CGFloat(subtitle.style.bottomMargin)
        let yTop = canvasSize.height - (yBottom + boxSize.height)
        return CGRect(x: x, y: yTop, width: boxSize.width, height: boxSize.height)
    }
}
