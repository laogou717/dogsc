import CoreGraphics
import Foundation
import RecorderCore

extension InkRenderer {
    func arrow() {
        let points = g.arrowPath()
        let start = points[0], tip = points[points.count - 1]
        let loop = g.kind == .loopArrow
        let weight = pen.stroke, length = g.headSize
        // Orient each head using the tangent at the tip, never the original
        // direction of the sticker or the first segment of the path.
        func atTip(_ p: [CGPoint], _ body: () -> Void) {
            guard p.count > 1, let last = p.last else { return }
            let a = p[p.count - 2]
            state {
                c.translateBy(x: last.x, y: last.y)
                c.rotate(by: atan2(last.y - a.y, last.x - a.x))
                body()
            }
        }
        switch pen.style {
        case .minimal:
            let end = loop ? 0.88 : 0.75
            let f = (1 - cos(Double.pi * phase(0.02, end))) / 2
            let visible = InkCurve.partial(points, f)
            stroke(visible, ink, weight)
            if f > 0.02 {
                atTip(visible) {
                    let a = 0.54 + 0.46 * ease(min(1, max(0, (f - 0.04) / 0.71))) + 0.08 * pulse(end - 0.12, end + 0.08)
                    c.setAlpha(min(1, (f - 0.02) / 0.13))
                    let side = length * a
                    stroke([.init(x: -side, y: -0.81 * side), .zero, .init(x: -side, y: 0.81 * side)], ink, weight)
                }
            }
            if !loop { circle(start, weight * 1.16 * spring(phase(0, 0.33)), fill: white, line: ink, width: weight * 0.78) }
        case .sketch:
            let f = phase(0.01, loop ? 0.76 : 0.58)
            brush(points, loop ? 0.35 * f + 0.65 * smooth(f) : smooth(f), weight)
            atTip(points) {
                var p = [CGPoint(x: -length, y: -length * 0.79)]
                InkCurve.cubic(&p, .init(x: -length * 0.74, y: -length * 0.65),
                               .init(x: -length * 0.31, y: -length * 0.24), .zero)
                InkCurve.cubic(&p, .init(x: -length * 0.28, y: length * 0.27),
                               .init(x: -length * 0.78, y: length * 0.56), .init(x: -length * 1.1, y: length * 0.65))
                brush(p, smooth(phase(loop ? 0.7 : 0.51, loop ? 0.96 : 0.9)), weight * 0.88)
            }
            rays(.init(x: tip.x + 8, y: -11), scale: min(0.95, w / 260), from: loop ? 0.75 : 0.64)
        case .gloss:
            let rim = weight * 0.27
            if loop {
                // Let the last part of the stem terminate under the triangular cap.
                tube(InkCurve.partial(points, 1 - min(0.14, length * 0.38 / w)),
                     smooth(phase(0.01, 0.75)), weight)
                let u = spring(phase(0.59, 1), 9, 6.5)
                if u > 0 {
                    atTip(points) {
                        c.setAlpha(phase(0.59, 0.67))
                        pivot(.init(x: -length * 0.68, y: 0), scale: u, angle: -0.45 * (1 - u))
                        let cap = CGMutablePath()
                        func point(_ x: Double, _ y: Double) -> CGPoint { .init(x: x * length, y: y * length) }
                        cap.move(to: point(-1, -0.56))
                        cap.addQuadCurve(to: point(-0.86, -0.65), control: point(-1, -0.76))
                        cap.addLine(to: point(-0.08, -0.085))
                        cap.addQuadCurve(to: point(-0.08, 0.085), control: point(0.08, 0))
                        cap.addLine(to: point(-0.86, 0.65))
                        cap.addQuadCurve(to: point(-1, 0.56), control: point(-1, 0.76))
                        cap.closeSubpath()
                        enamel(cap, rim: rim, shine: [.init(x: -0.88 * length, y: -0.24 * length),
                            .init(x: -0.88 * length, y: -0.48 * length), .init(x: -0.52 * length, y: -0.29 * length)])
                    }
                }
            } else {
                let f = spring(phase(0.02, 0.96), 10, 6.5)
                guard f > 0 else { return }
                // Grow towards the endpoint without moving the anchor. Build
                // a tapered band from local normals so long arrows stay slim.
                let full = InkCurve.partial(points, smooth(min(1, f * 0.94 + 0.06)))
                guard full.count > 1, let end = full.last else { return }
                let size = length * min(1, f * 1.4)
                let cutoff = full.lastIndex { hypot(end.x - $0.x, end.y - $0.y) >= size } ?? 0
                let base = full[cutoff]
                let angle = atan2(end.y - base.y, end.x - base.x)
                let nx = -sin(angle), ny = cos(angle)
                var upper = [CGPoint](), lower = [CGPoint]()
                for i in 0...cutoff {
                    let a = full[max(0, i - 1)], b = full[min(full.count - 1, i + 1)], p = full[i]
                    let u = Double(i) / Double(max(1, cutoff))
                    let d = max(hypot(b.x - a.x, b.y - a.y), 0.001)
                    let r = weight * (0.065 + 0.44 * sqrt(u)) * min(1, f * 1.4)
                    let dx = -(b.y - a.y) * r / d, dy = (b.x - a.x) * r / d
                    upper.append(.init(x: p.x - dx, y: p.y - dy))
                    lower.append(.init(x: p.x + dx, y: p.y + dy))
                }
                let half = max(size * 0.63, weight * 0.71 * min(1, f))
                let top = CGPoint(x: base.x - nx * half, y: base.y - ny * half)
                let bottom = CGPoint(x: base.x + nx * half, y: base.y + ny * half)
                let outline = path(upper + [top, end, bottom] + lower.reversed(), closed: true)
                let shine = upper.dropFirst(3).dropLast(3).map { CGPoint(x: $0.x, y: $0.y + weight * 0.16) }
                state {
                    c.setAlpha(phase(0.02, 0.25))
                    pivot(end, scale: 1 + 0.033 * pulse(0.48, 0.79))
                    enamel(outline, rim: rim, shine: shine)
                    stroke([.init(x: top.x + nx * half * 0.42, y: top.y + ny * half * 0.42),
                            .init(x: top.x + nx * half * 0.23, y: top.y + ny * half * 0.23),
                            .init(x: (top.x + end.x) / 2 + nx * 4, y: (top.y + end.y) / 2 + ny * 4)],
                           Self.rgb(0xffffff, 0.71), rim * 0.5)
                }
            }
            let p = loop ? CGPoint(x: -w * 0.36, y: -min(w * 0.08, 34)) : points[points.count / 4]
            glints([(p.x, p.y - weight - 10, 13), (p.x + 23, p.y - weight - 24, 7)])
        }
    }

    func underline() {
        let x = w / 2
        switch pen.style {
        case .minimal:
            stroke([.init(x: -x, y: 0), .init(x: x, y: 0)], ink, pen.stroke, smooth(phase(0.02, 0.81)))
        case .sketch:
            var line = [CGPoint(x: -x, y: 0)]
            let a = min(w * 0.042, 16)
            InkCurve.cubic(&line, .init(x: -x * 0.24, y: -a), .init(x: x * 0.48, y: -a * 0.58), .init(x: x, y: 0))
            brush(line, smooth(phase(0, 0.55)), pen.stroke)
            var echo = [CGPoint(x: x * 0.82, y: a * 1.35)]
            InkCurve.cubic(&echo, .init(x: x * 0.47, y: a), .init(x: x * 0.17, y: a), .init(x: -x * 0.35, y: 1.44 * a))
            brush(echo, smooth(phase(0.53, 0.91)), 0.53 * pen.stroke)
        case .gloss:
            let count = max(1, (w / 125).rounded())
            let a = min(pen.stroke * 0.54, w * 0.084, 19)
            let steps = Int(count) * 36
            let points: [CGPoint] = (0...steps).map { i in
                let u = Double(i) / Double(steps)
                return CGPoint(x: w * u - x, y: a * sin(u * count * 2 * .pi))
            }
            tube(points, smooth(phase(0.03, 0.81)), pen.stroke)
            glints([(x + 14, -17, 10), (x + 34, -5, 6)], from: 0.64)
        }
    }
}
