import CoreGraphics
import RecorderCore

/// The selector uses points with a bottom-left origin. ScreenCaptureKit
/// takes points from the top left. Join them on the backing pixel grid;
/// encoders using 4:2:0 need even extents, not an even starting coordinate.
struct CaptureRegionGrid {
    static let minimum = 64.0
    let bounds: CGRect
    let scale: CGFloat

    var minimumSide: CGFloat { Self.minimum / scale }
    func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
    func point(_ p: CGPoint) -> CGPoint { CGPoint(x: pixel(p.x), y: pixel(p.y)) }

    /// Rect in the API's top-left coordinate system. Clip partial edge
    /// pixels inward; CGRect.integral would include the adjacent content.
    func sourceRect(_ input: NormalizedRect) -> CGRect? {
        let value = input.constrained()
        guard input.x.isFinite, input.y.isFinite, input.width.isFinite, input.height.isFinite,
              value.width > 0, value.height > 0, input.x >= 0, input.y >= 0 else { return nil }
        func axis(_ start: CGFloat, _ size: CGFloat, _ span: CGFloat) -> (CGFloat, CGFloat) {
            let pixels = span * scale
            // A round trip through the normalized project coordinates can
            // turn 64 px into 63.9999999999 px on a non-power-of-two display.
            let a = (start * pixels - 1e-7).rounded(.up)
            let b = ((start + size) * pixels + 1e-7).rounded(.down)
            let extent = ((b - a) / 2).rounded(.down) * 2
            return (a / scale, extent / scale)
        }
        let x = axis(value.x, value.width, bounds.width)
        let y = axis(value.y, value.height, bounds.height)
        guard x.1 >= minimumSide, y.1 >= minimumSide else { return nil }
        return CGRect(x: x.0, y: y.0, width: x.1, height: y.1)
    }

    func selection(_ value: NormalizedRect) -> CGRect? {
        guard let rect = sourceRect(value) else { return nil }
        return CGRect(x: bounds.minX + rect.minX, y: bounds.maxY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    func normalized(_ selection: CGRect) -> NormalizedRect {
        NormalizedRect(x: (selection.minX - bounds.minX) / bounds.width,
                       y: (bounds.maxY - selection.maxY) / bounds.height,
                       width: selection.width / bounds.width, height: selection.height / bounds.height).constrained()
    }

    func centered(_ size: CGSize, at center: CGPoint) -> CGRect {
        let x = min(max(pixel(center.x - size.width / 2), bounds.minX), bounds.maxX - size.width)
        let y = min(max(pixel(center.y - size.height / 2), bounds.minY), bounds.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Snap a locked preset to whole pairs of backing pixels. Arbitrary
    /// user-defined ratios take the nearest even width and height.
    func fitted(_ proposed: CGSize, limit: CGSize, aspect: CGFloat?) -> CGSize {
        func even(_ length: CGFloat, _ maxLength: CGFloat) -> CGFloat {
            let pixels = min((maxLength * scale / 2).rounded(.down),
                             max(Self.minimum / 2, (length * scale / 2).rounded()))
            return max(0, pixels * 2 / scale)
        }
        guard let aspect, aspect > 0 else {
            return CGSize(width: even(proposed.width, limit.width), height: even(proposed.height, limit.height))
        }
        let unit: CGSize?
        switch aspect {
        case 16.0 / 9: unit = CGSize(width: 32, height: 18)
        case 9.0 / 16: unit = CGSize(width: 18, height: 32)
        case 4.0 / 3: unit = CGSize(width: 8, height: 6)
        case 1: unit = CGSize(width: 2, height: 2)
        default: unit = nil
        }
        let h = (proposed.height + proposed.width * aspect) / (1 + aspect * aspect)
        if let unit {
            let minCount = (Self.minimum / min(unit.width, unit.height)).rounded(.up)
            let maxCount = (min(limit.width / unit.width, limit.height / unit.height) * scale).rounded(.down)
            if minCount <= maxCount {
                let k = min(maxCount, max(minCount, (h * scale / unit.height).rounded())) / scale
                return CGSize(width: k * unit.width, height: k * unit.height)
            }
        }
        let height = min(max(h, minimumSide, minimumSide / aspect), limit.height, limit.width / aspect)
        return CGSize(width: even(height * aspect, limit.width), height: even(height, limit.height))
    }

    /// A zero direction pins the midpoint of the opposite side. Corner
    /// drags pin the opposite corner. New strokes can grow away from an edge.
    func resized(anchor: CGPoint, pointer: CGPoint, direction: CGPoint,
                 original: CGSize, aspect: CGFloat?) -> CGRect {
        let dx = direction.x, dy = direction.y
        func span(_ d: CGFloat, _ a: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            d == 0 ? 2 * min(a - low, high - a) : (d < 0 ? a - low : high - a)
        }
        let maximum = CGSize(width: span(dx, anchor.x, bounds.minX, bounds.maxX),
                             height: span(dy, anchor.y, bounds.minY, bounds.maxY))
        var size = CGSize(width: dx == 0 ? original.width : max(0, (pointer.x - anchor.x) * dx),
                          height: dy == 0 ? original.height : max(0, (pointer.y - anchor.y) * dy))
        if let aspect {
            if dx == 0 { size.width = size.height * aspect }
            if dy == 0 { size.height = size.width / aspect }
        }
        size = fitted(size, limit: maximum, aspect: aspect)
        return centered(size, at: CGPoint(x: anchor.x + dx * size.width / 2,
                                           y: anchor.y + dy * size.height / 2))
    }
}
