import CoreGraphics
import Foundation
import RecorderCore

/// A single local plane for the pen, the selection handles and the renderer.
/// The centre of the span is (0,0); y increases down, before clip rotation.
struct InkGeometry {
    static let reference = 1920.0
    let design: StickerDesign
    let kind: StickerInk.Kind
    let pen: StickerInk
    let width: Double

    init?(_ design: StickerDesign?, width: Double) {
        guard let design, let kind = design.inkKind, let motion = design.motion, motion.isValid,
              width.isFinite, (0.02...1.5).contains(width) else { return nil }
        self.design = design
        self.kind = kind
        pen = motion
        self.width = width * Self.reference
    }

    var height: Double {
        switch kind {
        case .focus, .encircle, .marker: pen.height * Self.reference
        case .pointer: width
        case .bubble: width * 0.53
        case .steps: width / Double(max(1, numbers.count)) * (numbers.count == 1 ? 1 : 0.81)
        case .arrow, .loopArrow:
            max(2 * abs(bend), headSize * 1.55, 0.13 * width, pen.stroke * 2,
                kind == .loopArrow ? width * 0.44 : 0)
        case .underline: max(24, pen.stroke + (pen.style == .minimal ? 0 : 28))
        }
    }
    var numbers: [Substring] {
        (design.text ?? "1 2 3").split(separator: " ").prefix(3).map { $0.prefix(3) }
    }
    var headSize: Double { min(pen.head, width * 0.38) }
    var radius: Double { min(pen.radius, width * 0.5, height * 0.5) }
    var bend: Double { pen.bend * width }
    var tip: CGPoint { .init(x: StickerInk.pointerTip.x * width, y: StickerInk.pointerTip.y * width) }
    var approach: CGPoint { .init(x: pen.approachX * Self.reference, y: pen.approachY * Self.reference) }

    /// Translate the small cursor surface, never rasterize the empty area
    /// between the pointer and a distant target.
    func paintOffset(_ progress: Double, rotation: Double) -> CGPoint {
        guard kind == .pointer, progress < 0.46 else { return .zero }
        let amount = pow(1 - max(0, progress) / 0.46, 3)
        let x = approach.x * amount, y = approach.y * amount
        return CGPoint(x: x * cos(rotation) - y * sin(rotation), y: x * sin(rotation) + y * cos(rotation))
    }
    var bendPoint: CGPoint { .init(x: kind == .loopArrow ? -0.06 * width : 0, y: bend) }
    var span: CGSize { .init(width: width, height: height) }

    /// Reserve only the bleed needed by the current pose. The editing handles
    /// use the unpadded span, including during an entrance or a pen change.
    func paintSize(_ t: Double) -> CGSize {
        var x = width / 2, y = height / 2
        let rim = pen.style == .gloss ? 19.0 : 5.0
        switch kind {
        case .arrow, .loopArrow:
            let cap = pen.style == .minimal ? pen.stroke * 1.85 : max(pen.stroke, 46)
            x += max(cap, headSize * 0.9 + pen.stroke * 0.55) + rim
            y += max(cap, headSize * 0.95 + pen.stroke * 0.55, 44) + rim
        case .underline:
            x += pen.stroke + (pen.style == .gloss ? 48 : 4)
            y += max(18, pen.stroke * 0.5) + rim
        case .encircle, .focus:
            // The round pen tip and the travelling elbows extend past
            // the settled outline during the first part of the animation.
            if pen.style == .minimal {
                let line = pen.stroke * (kind == .encircle && t < 1 ? 1.25 : 0.5) + rim
                x += line + (kind == .focus && t < 1 ? min(x * 0.24, 42) : 0)
                y += line + (kind == .focus && t < 1 ? min(y * 0.38, 32) : 0)
            } else {
                let line = pen.stroke * (pen.style == .gloss ? 1.18 : 0.84)
                x += line + (kind == .focus && pen.style == .gloss && t < 1 ? 61 : 44) + rim
                y += line + (kind == .focus && pen.style == .gloss && t < 1 ? y * 0.06 : 0) + 44 + rim
            }
        case .marker:
            x += 35
            y += 48
        case .steps:
            x += height * 0.35 + 21
            y += height * (t < 1 ? 0.82 : 0.32) + 18
        case .bubble:
            x += width * (pen.style == .minimal ? 0.07 : 0.18)
            y += width * (pen.style == .minimal ? 0.06 : 0.13)
        case .pointer:
            x = width * 1.18
            y = width * 1.18
        }
        return .init(width: ceil(x) * 2, height: ceil(y) * 2)
    }

    /// Sample in local coordinates, then reveal by travelled distance. Even
    /// the loop and a steep bend finish at precisely the authored endpoint.
    func arrowPath() -> [CGPoint] {
        let w = width
        let a = CGPoint(x: -w / 2, y: 0), z = CGPoint(x: w / 2, y: 0)
        var points = [a]
        if kind == .loopArrow {
            let scale = min(w, 520)
            let sign: Double = bend > 0 ? -1 : 1
            let high = bendPoint
            let start = CGPoint(x: high.x - 0.03 * scale, y: sign * 0.04 * scale)
            let end = CGPoint(x: high.x + scale * 0.18, y: -sign * 0.015 * scale)
            InkCurve.cubic(&points, .init(x: -w * 0.36, y: sign * scale * 0.21),
                           .init(x: high.x - scale * 0.18, y: sign * scale * 0.18), start)
            InkCurve.cubic(&points, .init(x: high.x + 0.12 * scale, y: bend * 0.34),
                           .init(x: high.x + 0.115 * scale, y: bend), high)
            InkCurve.cubic(&points, .init(x: high.x - 0.135 * scale, y: bend),
                           .init(x: high.x - 0.08 * scale, y: end.y), end)
            InkCurve.cubic(&points, .init(x: w * 0.25, y: end.y), .init(x: w * 0.37, y: 0), z)
        } else {
            for i in 1...96 {
                let t = Double(i) / 96
                let jog = pen.style == .minimal ? sin(2 * .pi * t) * min(0.055 * w, 32) : 0
                points.append(CGPoint(x: w * (t - 0.5), y: 4 * bend * t * (1 - t) + jog))
            }
            points[points.count - 1] = z
        }
        return points
    }
}

enum InkCurve {
    static func cubic(_ points: inout [CGPoint], _ a: CGPoint, _ b: CGPoint, _ end: CGPoint, count: Int = 26) {
        guard let start = points.last else { return }
        for index in 1...count {
            let t = Double(index) / Double(count), s = 1 - t
            let c0 = s * s * s, c1 = 3 * s * s * t, c2 = 3 * s * t * t, c3 = t * t * t
            let x = start.x * c0 + a.x * c1 + b.x * c2 + end.x * c3
            let y = start.y * c0 + a.y * c1 + b.y * c2 + end.y * c3
            points.append(CGPoint(x: x, y: y))
        }
    }

    static func partial(_ points: [CGPoint], _ t: Double) -> [CGPoint] {
        guard t > 0, points.count > 1 else { return [] }
        guard t < 1 else { return points }
        let lengths = zip(points, points.dropFirst()).map { a, b in hypot(a.x - b.x, a.y - b.y) }
        var distance = lengths.reduce(0, +) * t
        for (i, span) in lengths.enumerated() {
            if span > 0, distance <= span {
                let a = points[i], b = points[i + 1]
                let f = distance / span
                return Array(points.prefix(i + 1)) + [CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)]
            }
            distance -= span
        }
        return points
    }
}

extension FrameStickerScene {
    func editingSize(canvasWidth: Double, image: CGSize?) -> CGSize {
        if let ink = InkGeometry(inkDesign, width: width) {
            let ratio = canvasWidth * scale / InkGeometry.reference
            return .init(width: ink.width * ratio, height: ink.height * ratio)
        }
        let w = canvasWidth * width * scale
        return .init(width: w, height: w * max(1, image?.height ?? 1) / max(1, image?.width ?? 1))
    }
}
