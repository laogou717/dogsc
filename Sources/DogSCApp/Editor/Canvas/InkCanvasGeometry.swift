import CoreGraphics
import Foundation
import RecorderCore

/// The same local positions feed both dots and the inverse editing transform.
/// Always measure from mouse-down, including during a rotated or scaled pose.
struct InkCanvasGeometry {
    enum Handle: Hashable {
        case start, end, bend, approach, target
        case edge(Int, Int)

        var title: String {
            switch self {
            case .start: "起点"
            case .end: "终点"
            case .bend: "弧度"
            case .approach: "指针起点"
            case .target: "点击位置"
            case let .edge(x, y): x == 0 ? "高度" : y == 0 ? "宽度" : "调整贴图大小"
            }
        }
    }

    let ink: InkGeometry
    let center: CGPoint
    let canvas: CGSize
    let angle: Double
    let scale: Double

    init?(_ scene: FrameStickerScene, canvas: CGSize) {
        guard let ink = InkGeometry(scene.inkDesign, width: scene.width), canvas.width > 0, canvas.height > 0,
              scene.scale > 0 else { return nil }
        self.ink = ink
        center = CGPoint(x: canvas.width * (scene.position.x + scene.offset.x),
                         y: canvas.height * (scene.position.y + scene.offset.y))
        self.canvas = canvas
        angle = scene.rotationRadians
        scale = canvas.width / InkGeometry.reference * scene.scale
    }

    var handles: [Handle] {
        if ink.kind.hasBox {
            return [.edge(-1, -1), .edge(1, -1), .edge(-1, 1), .edge(1, 1),
                    .edge(-1, 0), .edge(1, 0), .edge(0, -1), .edge(0, 1)]
        }
        if ink.kind == .pointer { return [.approach, .target] }
        if ink.kind.isArrow { return [.start, .end, .bend] }
        return ink.kind == .underline ? [.start, .end] : []
    }

    private func toView(_ dx: Double, _ dy: Double) -> CGPoint {
        CGPoint(x: scale * (dx * cos(angle) - dy * sin(angle)), y: scale * (dx * sin(angle) + dy * cos(angle)))
    }

    func point(_ handle: Handle) -> CGPoint {
        let d: CGPoint
        switch handle {
        case .start, .end:
            let sign = (handle == .start) != ink.design.mirrored ? -1.0 : 1.0
            d = toView(ink.width * sign / 2, 0)
        case .bend:
            d = toView(ink.bendPoint.x, ink.bendPoint.y)
        case .approach:
            d = toView(ink.tip.x + ink.approach.x, ink.tip.y + ink.approach.y)
        case .target:
            d = toView(ink.tip.x, ink.tip.y)
        case let .edge(x, y):
            d = toView(ink.width * Double(x) / 2, ink.height * Double(y) / 2)
        }
        return CGPoint(x: center.x + d.x, y: center.y + d.y)
    }

    func dragging(_ handle: Handle, by delta: CGSize, from original: StickerClip) -> StickerClip {
        var clip = original
        guard var pen = clip.design?.motion, delta.width.isFinite, delta.height.isFinite,
              delta != .zero else { return clip }
        let dx = (delta.width * cos(angle) + delta.height * sin(angle)) / scale
        let dy = (delta.height * cos(angle) - delta.width * sin(angle)) / scale
        func fraction(_ translation: CGPoint) -> Double {
            func edge(_ p: Double, _ d: Double) -> Double {
                if d > 0 { return (1 - p) / d }
                if d < 0 { return -p / d }
                return 1
            }
            return min(1, max(0, min(edge(original.position.x, translation.x / canvas.width),
                                     edge(original.position.y, translation.y / canvas.height))))
        }
        func shift(_ v: CGPoint, _ amount: Double) {
            clip.position.x = min(1, max(0, original.position.x + v.x * amount / canvas.width))
            clip.position.y = min(1, max(0, original.position.y + v.y * amount / canvas.height))
        }

        switch handle {
        case let .edge(x, y):
            let w = min(1.5, max(0.02, original.width + Double(x) * dx / InkGeometry.reference))
            let h = min(2, max(0.005, pen.height + Double(y) * dy / InkGeometry.reference))
            let shiftBy = toView(Double(x) * (w - original.width) * InkGeometry.reference / 2,
                                 Double(y) * (h - pen.height) * InkGeometry.reference / 2)
            let f = fraction(shiftBy)
            shift(shiftBy, f)
            // At a stop, subtracting and adding the original extent can
            // round below the model minimum. Keep the exact clamped value.
            clip.width = f == 1 ? w : min(1.5, max(0.02, original.width + (w - original.width) * f))
            pen.height = f == 1 ? h : min(2, max(0.005, pen.height + (h - pen.height) * f))
        case .start, .end:
            let sign = (handle == .start) != ink.design.mirrored ? -1.0 : 1.0
            let span = ink.width * scale
            let oldX = span * cos(angle), oldY = span * sin(angle)
            let vx = oldX + sign * delta.width, vy = oldY + sign * delta.height
            let length = hypot(vx, vy)
            let capped = min(1.5 * InkGeometry.reference * scale, max(0.02 * InkGeometry.reference * scale, length))
            let turn = length > 0.0001 ? atan2(vy, vx) : angle
            let shiftBy = CGPoint(x: sign * (capped * cos(turn) - oldX) / 2,
                                  y: sign * (capped * sin(turn) - oldY) / 2)
            let f = fraction(shiftBy)
            let x = oldX + 2 * shiftBy.x * f * sign, y = oldY + 2 * shiftBy.y * f * sign
            let final = hypot(x, y) / (scale * InkGeometry.reference)
            guard final >= 0.02 - 1e-9 else { return original }
            shift(shiftBy, f)
            clip.width = min(1.5, max(0.02, final))
            clip.rotationDegrees = atan2(y, x) * 180 / .pi
        case .bend:
            pen.bend = min(1, max(-1, pen.bend + dy / ink.width))
        case .approach, .target:
            let move = CGPoint(x: delta.width, y: delta.height)
            let distance = handle == .target ? -fraction(move) : 1
            if handle == .target { shift(move, -distance) }
            pen.approachX = min(5, max(-5, pen.approachX + distance * dx / InkGeometry.reference))
            pen.approachY = min(5, max(-5, pen.approachY + distance * dy / InkGeometry.reference))
        }
        clip.design?.motion = pen
        return clip
    }
}
