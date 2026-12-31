import CoreGraphics
import Foundation
import RecorderCore

extension InkRenderer {
    func pointer() {
        let u = ease(phase(0, 0.46)), press = pulse(0.39, 0.63)
        c.translateBy(x: g.tip.x, y: g.tip.y)
        c.scaleBy(x: w / 58, y: w / 58)
        state {
            c.setAlpha(phase(0.015, 0.17))
            let s = 1 - 0.14 * press + 0.044 * pulse(0.57, 0.82)
            pivot(scale: s, angle: (1 - u) * 0.175 + 0.105 * press, yScale: s - 0.045 * press)
            switch pen.style {
            case .minimal:
                let p = CGMutablePath()
                p.move(to: .init(x: 0, y: 1))
                p.addQuadCurve(to: .init(x: 2, y: 0), control: .init(x: 0, y: -2))
                p.addLine(to: .init(x: 43, y: 32))
                p.addQuadCurve(to: .init(x: 42, y: 36), control: .init(x: 46, y: 35))
                p.addLine(to: .init(x: 23, y: 37))
                p.addLine(to: .init(x: 12, y: 54))
                p.addQuadCurve(to: .init(x: 9, y: 53), control: .init(x: 10, y: 57))
                p.closeSubpath()
                shadow(depth: 2.5, blur: 5, color: Self.rgb(0x1b2540, 0.22))
                draw(p, fill: ink, line: white, width: 3.9)
            case .sketch:
                let p = path([.zero, .init(x: 4, y: 20), .init(x: 9, y: 53), .init(x: 20, y: 41),
                              .init(x: 28, y: 58), .init(x: 38, y: 52), .init(x: 29, y: 36),
                              .init(x: 49, y: 34), .init(x: 18, y: 11)], closed: true)
                state { c.translateBy(x: -3, y: 3); draw(p, fill: gold, line: gold, width: 2) }
                draw(p, fill: paper, line: black, width: 3.8)
                draw(path([.init(x: 6, y: 9), .init(x: 22, y: 19), .init(x: 12, y: 25)], closed: true), fill: ink)
                stroke([.init(x: 16, y: 36), .init(x: 11, y: 42), .init(x: 9, y: 31)], black, 1.7)
                stroke([.init(x: 27, y: 32), .init(x: 39, y: 31)], black, 1.7)
            case .gloss:
                let p = CGMutablePath()
                p.move(to: .init(x: 1, y: 6))
                p.addQuadCurve(to: .init(x: 6, y: 2), control: .init(x: -1, y: -2))
                p.addLine(to: .init(x: 51, y: 31))
                p.addQuadCurve(to: .init(x: 49, y: 39), control: .init(x: 58, y: 37))
                p.addLine(to: .init(x: 29, y: 41))
                p.addLine(to: .init(x: 17, y: 56))
                p.addQuadCurve(to: .init(x: 10, y: 55), control: .init(x: 11, y: 63))
                p.closeSubpath()
                enamel(p, rim: 4.7, shine: [.init(x: 9, y: 22), .init(x: 6.6, y: 8.4), .init(x: 22, y: 17.5)])
            }
        }
        switch pen.style {
        case .minimal:
            for i in [0.0, 1.0] {
                let f = phase(0.455 + 0.08 * i, 0.87 + 0.1 * i)
                if f > 0, f < 1 {
                    circle(.zero, 8 + 29 * ease(f), line: tint(ink, 0, alpha: min(f * 12, 1) * (1 - f) * 0.82), width: 3)
                }
            }
        case .sketch:
            let rays = [(-10.0, 3.0, -30.0, 8.0), (-3, -10, -6, -32), (8, -10, 19, -30), (12, -2, 33, -6)]
            pivot(scale: 1 + 0.11 * pulse(0.51, 0.88))
            for (i, v) in rays.enumerated() {
                let d = Double(i) * 0.026
                brush([.init(x: v.0, y: v.1), .init(x: v.2, y: v.3)], ease(phase(0.46 + d, 0.66 + d)), 5.4, dry: false)
            }
        case .gloss:
            glints([(7, -27, 10), (-16, 5, 5), (30, -12, 8)], from: 0.47)
        }
    }

    func steps() {
        let numbers = g.numbers
        let count = Double(numbers.count)
        let spacing = (w - h) / max(1, count - 1)
        for (i, value) in numbers.enumerated() {
            let start = 0.205 * Double(i)
            guard t > start else { continue }
            state {
                c.translateBy(x: spacing * (Double(i) - (count - 1) * 0.5), y: 0)
                c.scaleBy(x: h / 60, y: h / 60)
                let tilt = [-0.12, 0.09, -0.072][i]
                switch pen.style {
                case .minimal:
                    let s = ease(phase(start, start + 0.23))
                    circle(.zero, 30 * s, fill: ink)
                    let f = ease(phase(start + 0.045, start + 0.33))
                    c.setAlpha(f)
                    text(String(value), at: .init(x: 0, y: (1 - f) * 9), size: 33, limit: 45, color: label)
                case .sketch:
                    c.rotate(by: tilt)
                    c.setAlpha(phase(start, start + 0.12))
                    circle(.zero, 28, fill: paper)
                    state {
                        let f = ease(phase(start + 0.03, start + 0.25))
                        c.clip(to: CGRect(x: -28, y: -28, width: 56, height: f * 56))
                        text(String(value), at: .zero, size: 37, limit: 44, color: black)
                    }
                    var p = [CGPoint(x: 17, y: -27)]
                    InkCurve.cubic(&p, .init(x: -11, y: -38), .init(x: -42, y: -9), .init(x: -26, y: 17))
                    InkCurve.cubic(&p, .init(x: -7, y: 44), .init(x: 35, y: 22), .init(x: 31, y: -7))
                    InkCurve.cubic(&p, .init(x: 28, y: -30), .init(x: 8, y: -33), .init(x: -12, y: -23))
                    brush(p, smooth(phase(start + 0.09, start + 0.43)), 5.6, dry: false)
                    if i == numbers.count - 1 { rays(.init(x: 34, y: -19), scale: 0.46, from: 0.71) }
                case .gloss:
                    let s = spring(phase(start, start + 0.51), 10, 6.3)
                    c.setAlpha(phase(start, start + 0.09))
                    c.translateBy(x: 0, y: -36 * (1 - s))
                    pivot(scale: 0.34 + 0.66 * s, angle: tilt + (i == 1 ? -0.4 : 0.4) * (s - 1),
                          yScale: 0.23 + 0.77 * s - 0.17 * pulse(start + 0.11, start + 0.19))
                    let rect = CGRect(x: -30, y: -30, width: 60, height: 60)
                    let shape = CGPath(roundedRect: rect, cornerWidth: 21, cornerHeight: 21, transform: nil)
                    enamel(shape, color: i == 1 ? Self.rgb(0xffbd26) : ink, rim: 4,
                           shine: [.init(x: -23, y: -12), .init(x: -18, y: -20), .init(x: -7, y: -24)])
                    text(String(value), at: .zero, size: 35, limit: 46, color: i == 1 ? Self.rgb(0x70350e) : label)
                    if i == numbers.count - 1 { glints([(37, -32, 10), (48, -18, 5)], from: 0.65) }
                }
            }
        }
    }

    func bubble() {
        let string = g.design.text ?? ""
        c.scaleBy(x: w / 150, y: w / 150)
        let anchor = CGPoint(x: 0, y: 40)
        let style = pen.style
        let bubble = CGMutablePath()
        let corner = style == .gloss ? 31.0 : 17
        bubble.move(to: .init(x: -75 + corner, y: -40))
        bubble.addLine(to: .init(x: 75 - corner, y: -40))
        bubble.addQuadCurve(to: .init(x: 75, y: -40 + corner), control: .init(x: 75, y: -40))
        bubble.addLine(to: .init(x: 75, y: 27 - corner))
        bubble.addQuadCurve(to: .init(x: 75 - corner, y: 27), control: .init(x: 75, y: 27))
        bubble.addLine(to: .init(x: 11, y: 27))
        bubble.addLine(to: .init(x: 2, y: 39))
        bubble.addQuadCurve(to: .init(x: -2, y: 39), control: .init(x: 0, y: 42))
        bubble.addLine(to: .init(x: -11, y: 27))
        bubble.addLine(to: .init(x: -75 + corner, y: 27))
        bubble.addQuadCurve(to: .init(x: -75, y: 27 - corner), control: .init(x: -75, y: 27))
        bubble.addLine(to: .init(x: -75, y: -40 + corner))
        bubble.addQuadCurve(to: .init(x: -75 + corner, y: -40), control: .init(x: -75, y: -40))
        bubble.closeSubpath()
        switch style {
        case .minimal:
            let u = ease(phase(0.04, 0.75))
            c.setAlpha(phase(0.02, 0.27))
            pivot(anchor, scale: 0.6 + 0.4 * u, yScale: u)
            state {
                shadow(depth: 2, blur: 4, color: Self.rgb(0x15204e, 0.16))
                draw(bubble, fill: ink)
            }
            c.setAlpha(phase(0.19, 0.58))
            text(string, at: .init(x: 0, y: -6), size: 26, limit: 126, color: label)
        case .sketch:
            let u = spring(phase(0, 0.8), 11, 7)
            c.setAlpha(phase(0, 0.14))
            pivot(anchor, scale: u, angle: (u - 1) * 0.16)
            let p = CGMutablePath()
            p.move(to: .init(x: -62, y: -25))
            p.addCurve(to: .init(x: 63, y: -31), control1: .init(x: -48, y: -43), control2: .init(x: 38, y: -48))
            p.addCurve(to: .init(x: 16, y: 26), control1: .init(x: 85, y: -16), control2: .init(x: 78, y: 25))
            p.addLine(to: .init(x: -7, y: 40))
            p.addLine(to: .init(x: -3, y: 26))
            p.addCurve(to: .init(x: -62, y: -25), control1: .init(x: -68, y: 29), control2: .init(x: -87, y: 4))
            p.closeSubpath()
            state { c.translateBy(x: -3, y: 4); draw(p, fill: gold) }
            draw(p, fill: paper, line: black, width: 3.3)
            rays(.init(x: 76, y: -26), scale: 0.55, from: 0.43)
            c.rotate(by: -0.052)
            c.setAlpha(phase(0.2, 0.35))
            text(string, at: .init(x: 0, y: -10), size: 24, limit: 117, color: black)
            brush([.init(x: -32, y: 10), .init(x: 4, y: 9), .init(x: 38, y: 11)],
                  smooth(phase(0.42, 0.86)), 4.6, dry: false)
        case .gloss:
            let u = spring(phase(0.02, 0.91), 10.2, 6)
            c.setAlpha(phase(0, 0.14))
            pivot(anchor, scale: 0.5 + u * 0.5, angle: (u - 1) * 0.14, yScale: u)
            enamel(bubble, rim: 4.9, shine: [.init(x: -66, y: -16), .init(x: -61, y: -28),
                                            .init(x: -45, y: -33), .init(x: 17, y: -33)])
            glints([(-83, -26, 11), (-93, -9, 6), (89, 15, 7)], from: 0.38)
            let f = spring(phase(0.17, 0.95), 9, 6)
            guard f > 0 else { return }
            pivot(.init(x: 0, y: -6), scale: f)
            text(string, at: .init(x: 0, y: -6), size: 26, limit: 121, color: label)
        }
    }
}
