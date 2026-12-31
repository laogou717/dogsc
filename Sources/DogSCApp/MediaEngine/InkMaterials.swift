import CoreGraphics
import Foundation
import RecorderCore

extension InkRenderer {
    /// Vary both edges along the *original* curve. A new sample exposes more
    /// of the same stroke without changing the pressure of earlier samples.
    func brush(_ points: [CGPoint], _ fraction: Double, _ width: Double,
               color: CGColor? = nil, broad: Bool = false, dry: Bool = true) {
        guard fraction > 0, points.count > 1 else { return }
        let color = color ?? ink
        let count = max(48, min(360, points.count * 2))
        var lengths = [0.0]
        for (a, b) in zip(points, points.dropFirst()) {
            lengths.append(lengths.last! + hypot(b.x - a.x, b.y - a.y))
        }
        guard let length = lengths.last, length > 0.001 else { return }
        var left = [CGPoint](), right = [CGPoint]()
        var hairs = Array(repeating: [CGPoint](), count: dry ? 5 : 0)
        var index = 1
        let end = Int(ceil(min(fraction, 1) * Double(count)))
        for step in 0...end {
            let u = min(fraction, Double(step) / Double(count))
            let distance = length * u
            while index < points.count - 1, lengths[index] <= distance { index += 1 }
            let span = max(0.0001, lengths[index] - lengths[index - 1])
            let a = points[index - 1], b = points[index]
            let dx = (b.x - a.x) / span, dy = (b.y - a.y) / span
            let x = a.x + dx * (distance - lengths[index - 1])
            let y = a.y + dy * (distance - lengths[index - 1])
            let pressure = broad ? 1 : 0.34 + 0.72 * pow(max(0, sin(.pi * pow(u, 0.84))), 0.63)
            let grain = dry ? 0.025 * sin(123 * u) + 0.022 * cos(237 * u) : 0
            let texture = broad ? min(80, width) : width
            let swath = pressure * (width + texture * (0.048 * sin(13 * u) + grain))
            let shift = texture * (0.028 * sin(14 * u) + 0.012 * sin(38 * u + 1))
            func edge(_ d: Double) -> CGPoint {
                // Use the upright edge of a flat marker nib. Widening the
                // stripe must not enlarge bristle gaps or tilt its ends.
                if broad { return CGPoint(x: x, y: y + d + shift) }
                return CGPoint(x: x - dy * (d + shift), y: y + dx * (d + shift))
            }
            left.append(edge(swath / 2))
            right.append(edge(-swath / 2))
            for n in hairs.indices {
                let k = Double(n)
                if u >= k * 0.083, u < 1 - k * 0.04 {
                    let s = n.isMultiple(of: 2) ? 1.0 : -1.0
                    let detail = min(swath, texture) * (0.03 + 0.023 * k + 0.018 * sin(19 * u + k))
                    hairs[n].append(edge(s * (swath * 0.5 + detail)))
                }
            }
        }
        draw(path(left + right.reversed(), closed: true), fill: color)
        let hairWidth = broad ? min(80, width) : width
        for (i, hair) in hairs.enumerated() { stroke(hair, color, max(0.48, hairWidth * (i > 1 ? 0.042 : 0.075))) }
    }

    func tube(_ line: [CGPoint], _ fraction: Double, _ width: Double) {
        let visible = InkCurve.partial(line, fraction)
        guard visible.count > 1 else { return }
        let p = path(visible)
        let rim = max(1.1, width * 0.255)
        func coat(_ dy: Double, _ thickness: Double, _ color: CGColor, _ dx: Double = 0) {
            state {
                c.translateBy(x: dx, y: dy)
                draw(p, line: color, width: thickness)
            }
        }
        coat(0.38 * width, width + rim * 2.3, Self.rgb(0x30215f, 0.085))
        coat(0.29 * width, width + rim * 2, Self.rgb(0xb4aacf, 0.52))
        coat(0.08 * width, width + rim * 2, white)
        coat(0.16 * width, width, tint(ink, -0.35))
        coat(0.05 * width, width, tint(ink, -0.14))
        coat(-0.05 * width, width * 0.95, ink)
        coat(-0.12 * width, width * 0.72, tint(ink, 0.17), -0.04 * width)
        coat(-0.21 * width, width * 0.43, tint(ink, 0.32), -0.12 * width)
        coat(-0.27 * width, width * 0.23, tint(ink, 0.53), -0.18 * width)
        coat(-0.29 * width, max(0.65, width * 0.095), Self.rgb(0xffffff, 0.83), -0.22 * width)
    }

    func gradient(_ shape: CGPath, _ colors: [CGColor]) {
        let rect = shape.boundingBoxOfPath
        guard !rect.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let stops = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) else { return }
        state {
            c.addPath(shape)
            c.clip()
            c.drawLinearGradient(stops, start: .init(x: rect.midX - rect.height * 0.14, y: rect.minY),
                                 end: .init(x: rect.midX + rect.height * 0.08, y: rect.maxY),
                                 options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
        }
    }

    /// Quartz shadow distances are in device pixels, unlike path widths.
    /// Follow the local pen scale, including thumbnail and export resolution.
    func shadow(depth: Double, blur: Double, color: CGColor) {
        let m = c.ctm
        let scale = sqrt(abs(m.a * m.d - m.b * m.c))
        c.setShadow(offset: .init(width: 0, height: -depth * scale), blur: blur * scale, color: color)
    }

    func enamel(_ shape: CGPath, color: CGColor? = nil, rim: Double, shine: [CGPoint] = []) {
        let tone = color ?? ink
        let depth = rim * 0.76
        state {
            c.translateBy(x: 0, y: depth * 0.54)
            shadow(depth: depth, blur: rim * 1.65, color: Self.rgb(0x32244c, 0.26))
            draw(shape, fill: white, line: white, width: 2 * rim)
        }
        for layer in [1.0, 0.48] {
            state {
                c.translateBy(x: 0, y: depth * layer)
                let shade = tint(tone, -0.33 * layer)
                draw(shape, fill: shade, line: shade, width: 0.5 * rim)
            }
        }
        gradient(shape, [tint(tone, 0.75), tint(tone, 0.36), tint(tone, 0.13), tone, tint(tone, -0.13)])
        state {
            c.addPath(shape)
            c.clip()
            c.translateBy(x: rim * 0.16, y: -rim * 0.35)
            draw(shape, line: tint(tone, -0.58, alpha: 0.32), width: rim * 0.58)
            c.translateBy(x: -rim * 0.08, y: rim * 0.64)
            draw(shape, line: Self.rgb(0xffffff, 0.42), width: rim * 0.32)
        }
        stroke(shine, Self.rgb(0xffffff, 0.72), rim * 0.54)
    }

    func glints(_ spots: [(Double, Double, Double)], from: Double = 0.48) {
        for (index, point) in spots.enumerated() {
            let f = phase(from + Double(index) * 0.07, 1)
            guard f > 0 else { continue }
            state {
                c.translateBy(x: point.0, y: point.1)
                c.rotate(by: 0.22 - 0.56 * (1 - ease(f)))
                let r = point.2 * spring(f, 10, 5.8)
                c.scaleBy(x: r, y: r)
                let star = CGMutablePath()
                star.move(to: CGPoint(x: 0, y: -1.2))
                for s in [1.0, -1.0] {
                    star.addCurve(to: .init(x: s, y: 0), control1: .init(x: s * 0.2, y: -s * 0.32),
                                  control2: .init(x: s * 0.34, y: -s * 0.18))
                    star.addCurve(to: .init(x: 0, y: 1.2 * s), control1: .init(x: 0.3 * s, y: 0.15 * s),
                                  control2: .init(x: 0.18 * s, y: 0.4 * s))
                }
                star.closeSubpath()
                gradient(star, [Self.rgb(0xfff293), gold, Self.rgb(0xff9507)])
            }
        }
    }

    func rays(_ start: CGPoint, scale: Double = 1, from: Double = 0.6, color: CGColor? = nil) {
        let lines = [(0.0, -10.0, 11.0, -31.0), (12, 1, 35, -15), (17, 13, 34, 12)]
        for (i, s) in lines.enumerated() {
            let f = ease(phase(from + Double(i) * 0.035, 0.92 + Double(i) * 0.023))
            brush([.init(x: start.x + s.0 * scale, y: start.y + s.1 * scale),
                   .init(x: start.x + s.2 * scale, y: start.y + s.3 * scale)],
                  f, scale * 5.5, color: color, dry: false)
        }
    }
}
