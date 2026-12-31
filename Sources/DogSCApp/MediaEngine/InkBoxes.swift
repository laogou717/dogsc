import CoreGraphics
import Foundation
import RecorderCore

extension InkRenderer {
    /// Redraw the four elbows using the requested radius at every size.
    /// The long edges may grow without changing the arm length or pen.
    func focus() {
        let x = w / 2, y = h / 2
        let r = max(0, g.radius)
        let a = min(x, max(r + 10, 61)), b = min(y, max(r + 9, 47))
        switch pen.style {
        case .minimal:
            let spring = spring(phase(0, 0.91), 9, 6)
            let f = ease(phase(0, 0.72))
            for sx in [-1.0, 1.0] {
                for sy in [-1.0, 1.0] {
                    state {
                        c.setAlpha(phase(0.03, 0.2))
                        c.translateBy(x: sx * (x + min(x * 0.24, 42) * (1 - spring)),
                                      y: sy * (y + min(y * 0.38, 32) * (1 - spring)))
                        c.scaleBy(x: -sx, y: -sy)
                        var arm = [CGPoint(x: 0, y: r)]
                        if r > 0 {
                            InkCurve.cubic(&arm, .init(x: 0, y: 0.448 * r), .init(x: 0.448 * r, y: 0),
                                           .init(x: r, y: 0), count: 14)
                        }
                        arm.append(.init(x: a, y: 0))
                        stroke(arm, ink, pen.stroke, f)
                        stroke([.init(x: 0, y: r), .init(x: 0, y: b)], ink, pen.stroke, f)
                    }
                }
            }
        case .sketch:
            // The small irregularities have a bounded amplitude. They do not
            // become long diagonal edges when the mark spans the canvas.
            let d = min(5, min(x, y) * 0.08)
            var p = [CGPoint(x: -x + r - d, y: -y + d)]
            InkCurve.cubic(&p, .init(x: -x * 0.3, y: -y - d), .init(x: x * 0.55, y: -y), .init(x: x - r, y: -y))
            InkCurve.cubic(&p, .init(x: x - 0.45 * r, y: -y), .init(x: x, y: -y + 0.45 * r), .init(x: x, y: -y + r))
            InkCurve.cubic(&p, .init(x: x - d, y: -0.36 * y), .init(x: x - d, y: y * 0.44), .init(x: x, y: y - r))
            InkCurve.cubic(&p, .init(x: x, y: y - 0.45 * r), .init(x: x - 0.45 * r, y: y), .init(x: x - r, y: y))
            InkCurve.cubic(&p, .init(x: x * 0.14, y: y - d), .init(x: 0, y: y + d * 0.7), .init(x: -x + r, y: y + d))
            InkCurve.cubic(&p, .init(x: -x + r * 0.45, y: y + d), .init(x: -x, y: y - r * 0.45), .init(x: -x, y: y - r))
            InkCurve.cubic(&p, .init(x: -x - d, y: y * 0.25), .init(x: -x - d, y: -y * 0.5), .init(x: -x, y: -y + r))
            InkCurve.cubic(&p, .init(x: -x, y: -y + r * 0.45), .init(x: -x + r * 0.45, y: -y + d), .init(x: -x + r, y: -y + d))
            let f = phase(0.01, 0.87)
            brush(p, f * 0.7 + 0.3 * smooth(f), pen.stroke)
            brush([.init(x: -x + r, y: -y + d), .init(x: -x * 0.5 + r * 0.5, y: -y + 1.7 * d),
                   .init(x: x * 0.24, y: -y + d / 2)], ease(phase(0.78, 0.98)), pen.stroke * 0.39)
            rays(.init(x: x + 9, y: -y - 7), scale: 0.82, from: 0.65)
        case .gloss:
            let f = spring(phase(0.03, 0.88), 10.5, 6)
            for s in [-1.0, 1.0] {
                state {
                    c.translateBy(x: s * (x + min(x * 0.38, 61) * (1 - f)), y: 0)
                    c.scaleBy(x: -s, y: 1)
                    c.setAlpha(phase(0.03, 0.17))
                    let half = y * (0.7 + 0.3 * f)
                    let r = min(r, half)
                    var side = [CGPoint(x: a, y: -half), .init(x: r, y: -half)]
                    InkCurve.cubic(&side, .init(x: r * 0.45, y: -half), .init(x: 0, y: -half + r * 0.45),
                                   .init(x: 0, y: -half + r), count: 14)
                    side.append(.init(x: 0, y: half - r))
                    InkCurve.cubic(&side, .init(x: 0, y: half - r * 0.45), .init(x: r * 0.45, y: half),
                                   .init(x: r, y: half), count: 14)
                    side.append(.init(x: a, y: half))
                    tube(side, ease(phase(0, 0.66)), pen.stroke)
                }
            }
            glints([(x + 9, y - 1, 16), (x + 26, y - 30, 8)], from: 0.5)
        }
    }

    func encircle() {
        let x = w / 2, y = h / 2
        let sweep = pen.style == .sketch ? -1.15 : 1.0
        let count = 216
        let tilt = pen.style == .minimal ? 0 : min(min(x, y) * 0.17, 23)
        let points: [CGPoint] = (0...count).map { i in
            let u = Double(i) / Double(count)
            let a = (u * sweep + (pen.style == .sketch ? 0.064 : 0)) * 2 * .pi
            let wobble = pen.style == .sketch ? (u - 0.4) * min(x, y, 250) * 0.105 : 0
            return .init(x: (x + wobble) * sin(a), y: -(y + wobble) * cos(a) - tilt * sin(a))
        }
        switch pen.style {
        case .minimal:
            let visible = InkCurve.partial(points, smooth(phase(0.03, 0.88)))
            stroke(visible, ink, pen.stroke)
            if let end = visible.last {
                circle(end, pen.stroke * 1.25 * phase(0, 0.06) * (1 - phase(0.84, 0.92)), fill: ink)
            }
        case .sketch:
            brush(points, smooth(phase(0, 0.8)), pen.stroke)
            let echo = Array(points[87...143].reversed()).map { CGPoint(x: $0.x, y: $0.y + min(y * 0.099, 10)) }
            brush(echo, smooth(phase(0.71, 0.96)), pen.stroke * 0.33, dry: false)
        case .gloss:
            let f = smooth(phase(0, 0.79))
            tube(points, f, pen.stroke)
            glints([(x * 0.81, -y * 0.97, 18), (x * 0.81 + 28, -y * 0.97 + 17, 8), (-x * 0.78, y, 9)], from: 0.56)
        }
    }

    func marker() {
        let x = w / 2, y = h / 2
        // The marker sits over real footage, so leave it translucent for
        // readable text. The shelf example has no mock text baked into it.
        switch pen.style {
        case .minimal:
            let f = smooth(phase(0.01, 0.83))
            guard f > 0 else { return }
            let skew = min(18, w * 0.2, h * 0.23)
            let a = -x + (w - skew) * f
            let edge = [CGPoint(x: a + skew, y: -y), .init(x: a, y: y)]
            draw(path([.init(x: -x + skew, y: -y)] + edge + [.init(x: -x, y: y)], closed: true),
                 fill: tint(ink, 0, alpha: 0.36))
            stroke(edge, tint(ink, 0, alpha: phase(0.01, 0.14) * (1 - phase(0.74, 0.91))), min(7, h * 0.1))
        case .sketch:
            let lineColor = Self.rgb(0xe94124)
            let d = min(6, h * 0.08)
            let f = smooth(phase(0.02, 0.67))
            state {
                let skew = min(0.19, 24 / h)
                c.concatenate(.init(a: 1, b: 0, c: -skew, d: 1, tx: 0, ty: 0))
                var p = [CGPoint(x: -x, y: 0)]
                InkCurve.cubic(&p, .init(x: -x / 3, y: d), .init(x: 0.2 * x, y: d * 0.5), .init(x: x, y: -d))
                brush(p, f, h * 0.95, color: tint(ink, 0, alpha: 0.51), broad: true)
                brush([.init(x: -x, y: y), .init(x: x * 0.92, y: y - d)], f,
                      min(14, max(1, h * 0.15)), color: tint(ink, -0.08, alpha: 0.36), broad: true)
            }
            brush([.init(x: -x * 0.88, y: y + d * 2.6), .init(x: x * 0.96, y: y + d)],
                  smooth(phase(0.58, 0.93)), min(7.4, h * 0.1), color: lineColor)
        case .gloss:
            let f = spring(phase(0.02, 0.9), 8.6, 6.4)
            guard f > 0 else { return }
            let length = min(w + 23, w * f)
            let rect = CGRect(x: -x, y: -y, width: length, height: h)
            let r = min(g.radius, length / 2)
            let p = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            let edge = min(6, y * 0.13)
            state {
                c.setAlpha(phase(0, 0.16))
                draw(p, line: Self.rgb(0xffffff, 0.89), width: edge * 1.8)
                gradient(p, [tint(ink, 0.48, alpha: 0.32), tint(ink, 0, alpha: 0.43)])
                draw(p, line: tint(ink, -0.09, alpha: 0.56), width: edge * 0.65)
                if length > 2 * r {
                    stroke([.init(x: -x + r, y: -y + edge), .init(x: -x + length - r, y: -y + edge)],
                           Self.rgb(0xffffff, 0.76), edge * 0.67)
                }
            }
            glints([(x * 0.68, -y - 9, 11), (x * 0.68 + 25, -y + 5, 6)])
        }
    }
}
