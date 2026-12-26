import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import RecorderCore

extension SharedFrameRenderer {
    /// Operate on the already-composited live picture, so camera, click ring,
    /// pointer and overlays share the same crop. Subtitles remain at reading size.
    nonisolated static func renderOpening(_ source: CIImage, _ opening: FrameOpening, extent: CGRect) -> CIImage {
        let w = extent.width, h = extent.height, unit = min(w, h)
        let center = CGPoint(x: extent.midX, y: extent.midY)
        let image = source.cropped(to: extent)
        func detail(_ scale: CGFloat, about p: CGPoint) -> CIImage {
            image.clampedToExtent().transformed(by: CGAffineTransform(
                a: scale, b: 0, c: 0, d: scale, tx: (1 - scale) * p.x, ty: (1 - scale) * p.y
            )).cropped(to: extent)
        }
        switch opening.preset {
        case .spotlight:
            let pull = 1 - opening.ramp(0.05, 1)
            let shade = 1 - opening.ramp(0.20, 0.84)
            let point = CGPoint(x: extent.minX + opening.focus.x * w, y: extent.maxY - opening.focus.y * h)
            let anchor = CGPoint(x: min(extent.maxX, max(extent.minX, point.x * 1.55 - center.x * 0.55)),
                                 y: min(extent.maxY, max(extent.minY, point.y * 1.55 - center.y * 0.55)))
            let scale = 1 + 0.66 * pull
            let shot = detail(scale, about: anchor)
            guard shade > 0.001 else { return shot }
            let mask = CIFilter.radialGradient()
            mask.center = CGPoint(x: anchor.x + scale * (point.x - anchor.x),
                                  y: anchor.y + scale * (point.y - anchor.y))
            mask.radius0 = Float(unit * (0.14 + 0.38 * (1 - shade)))
            mask.radius1 = Float(unit * (0.58 + 0.66 * (1 - shade)))
            mask.color0 = .white
            mask.color1 = .black
            guard let gradient = mask.outputImage else { return shot }
            let field = fastGaussianBlur(shot, radius: unit * 0.009 * shade, extent: extent)
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: -0.15 * shade, kCIInputSaturationKey: 1 - 0.42 * shade
                ])
            return shot.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputMaskImageKey: gradient.cropped(to: extent), kCIInputBackgroundImageKey: field
            ]).cropped(to: extent)

        case .triptych:
            // Three live macro crops. Offset their pulls, align all pictures
            // before the last hairline recedes. Portrait compositions use rows.
            let horizontal = w >= h
            let side = (horizontal ? w : h) * (0.31 - 0.14 * opening.ramp(0.08, 0.92))
            let seam = max(1, unit * 0.005) * (1 - opening.ramp(0.52, 0.97))
            var shot = detail(1 + 0.43 * (1 - opening.ramp(0.16, 1)), about: center)
            for leading in [true, false] {
                let pull = 1 - (leading ? opening.ramp(0, 0.74) : opening.ramp(0.09, 0.88))
                let anchor = CGPoint(x: extent.minX + w * (leading ? 0.26 : 0.76),
                                     y: extent.minY + h * (leading ? 0.74 : 0.28))
                let panel = detail(1 + (leading ? 1.12 : 0.87) * pull, about: anchor)
                    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 - 0.54 * pull])
                let edge: CGRectEdge = horizontal ? (leading ? .minXEdge : .maxXEdge) : (leading ? .maxYEdge : .minYEdge)
                let (crop, rest) = extent.divided(atDistance: side, from: edge)
                shot = panel.cropped(to: crop).composited(over: shot)
                if seam > 0 {
                    let line = rest.divided(atDistance: seam, from: edge).slice
                    let ink = CIColor(red: 0.04, green: 0.06, blue: 0.11, alpha: min(1, seam))
                    shot = CIImage(color: ink).cropped(to: line).composited(over: shot)
                }
            }
            return shot.cropped(to: extent)

        case .headline:
            let ink = 1 - opening.ramp(0.48, 0.98)
            guard ink > 0.001 else { return image }
            let shot = detail(1 + 0.14 * ink, about: center)
            let defocused = fastGaussianBlur(shot, radius: unit * 0.014 * ink, extent: extent)
            let navy = CIImage(color: CIColor(red: 0.015, green: 0.052, blue: 0.16, alpha: 0.74 * ink))
            var poster = navy.cropped(to: extent).composited(over: defocused)
            guard let type = OpeningType.image(opening.headline, in: extent.size) else { return image }
            let enter = 1 - opening.ramp(0, 0.48)
            let exit = opening.ramp(0.48, 0.87)
            let size = type.extent.size
            let scale = 1 + enter * 0.09
            let x = center.x - size.width * scale / 2
            let y = center.y - size.height / 2 + unit * 0.015
            let title = type.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                tx: x, ty: y + (enter * 0.23 - exit * 1.2) * size.height))
            let window = CGRect(x: extent.minX, y: y, width: w, height: size.height * 1.4)
            poster = title.cropped(to: window).composited(over: poster)
            let length = size.width * (0.12 + 0.88 * opening.ramp(0, 0.42)) * (1 - exit)
            if length > 0 {
                let line = CGRect(x: center.x - size.width / 2 + size.width * exit, y: y - 0.014 * unit,
                                  width: length, height: 0.011 * unit)
                poster = CIImage(color: CIColor(red: 0.1, green: 0.53, blue: 1))
                    .cropped(to: line).composited(over: poster)
            }
            return poster.cropped(to: extent)
        default:
            return image
        }
    }
}

private enum OpeningType {
    private final class Cache: @unchecked Sendable {
        let images = NSCache<NSString, CIImage>()
        init() { images.totalCostLimit = 24 * 1024 * 1024 }
    }
    private static let cache = Cache()

    static func image(_ text: String, in size: CGSize) -> CIImage? {
        let key = "\(size.width)x\(size.height):\(text)" as NSString
        if let image = cache.images.object(forKey: key) { return image }
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 128, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let box = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(size.width * 0.73 / box.width, size.height * 0.23 / box.height, size.width / 370)
        let margin = max(2, ceil(7 * scale))
        let w = Int(ceil(box.width * scale + 2 * margin)), h = Int(ceil(box.height * scale + 2 * margin))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: margin - box.minX * scale, y: margin - box.minY * scale)
        ctx.scaleBy(x: scale, y: scale)
        CTLineDraw(line, ctx)
        guard let bitmap = ctx.makeImage() else { return nil }
        let result = CIImage(cgImage: bitmap)
        cache.images.setObject(result, forKey: key, cost: h * ctx.bytesPerRow)
        return result
    }
}
