import SwiftUI

/// DogSC recording controls share a 20-point optical grid, independent of system symbols.
struct RecorderGlyph: View {
    enum Mark { case display, window, region, phone, camera, mic, speaker, dots, arrows, note, pause, play }
    let mark: Mark
    let size: CGFloat
    let muted: Bool
    init(_ mark: Mark, _ size: CGFloat = 16, muted: Bool = false) {
        self.mark = mark
        self.size = size
        self.muted = muted
    }
    var body: some View {
        Canvas { ctx, _ in
            let scale = size / 20
            ctx.scaleBy(x: scale, y: scale)
            var face = Path(), line = Path(), solid = Path()
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat = 2) -> Path {
                Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r)
            }
            func stroke(_ points: (CGFloat, CGFloat)...) -> Path {
                var p = Path()
                p.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
                return p
            }
            func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                solid.addEllipse(in: .init(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            switch mark {
            case .display:
                face = box(2.5, 4, 15, 10)
                line = face
                line.addPath(stroke((10, 14), (10, 16.5)))
                line.addPath(stroke((7, 16.5), (13, 16.5)))
            case .window:
                line = box(3, 4, 14, 12)
                face = box(3, 4, 14, 3.5, 1.5)
                line.addPath(stroke((3, 7.5), (17, 7.5)))
                dot(5.5, 5.8, 0.86)
                dot(7.7, 5.8, 0.86)
            case .region:
                for i in 0..<4 {
                    line.addPath(stroke((3.5, 7), (3.5, 4.5), (4.5, 3.5), (7, 3.5)),
                                 transform: CGAffineTransform(translationX: 10, y: 10)
                                    .rotated(by: CGFloat(i) * .pi / 2).translatedBy(x: -10, y: -10))
                }
            case .phone:
                face = box(6, 3, 8, 14)
                line = face
                solid = box(8.5, 14.5, 3, 1, 0.5)
            case .mic:
                face = box(7.5, 3, 5, 9, 2.5)
                line = face
                line.move(to: CGPoint(x: 5, y: 10))
                line.addArc(center: CGPoint(x: 10, y: 10), radius: 5, startAngle: .degrees(180),
                            endAngle: .degrees(0), clockwise: true)
                line.addPath(stroke((10, 15), (10, 17)))
                if muted { line.addPath(stroke((3, 3), (17, 17))) }
            case .camera:
                face = box(2.5, 5, 11, 10)
                line = face
                line.addPath(stroke((13.5, 9), (17.5, 6.5), (17.5, 13.5), (13.5, 11)))
                if muted { line.addPath(stroke((3, 3), (17, 17))) }
            case .speaker:
                face = stroke((3.5, 8), (6.5, 8), (10.5, 5), (10.5, 15), (6.5, 12), (3.5, 12))
                face.closeSubpath()
                line = face
                if muted {
                    line.addPath(stroke((13, 8), (17, 12)))
                    line.addPath(stroke((17, 8), (13, 12)))
                } else {
                    line.move(to: CGPoint(x: 13.5, y: 7.5))
                    line.addArc(center: CGPoint(x: 13.5, y: 10), radius: 2.5, startAngle: .degrees(-90),
                                endAngle: .degrees(90), clockwise: false)
                }
            case .dots:
                for x: CGFloat in [5, 10, 15] { dot(x, 10, 1.66) }
            case .arrows:
                line = stroke((5, 12), (10, 7), (15, 12))
                line.addPath(stroke((5, 28), (10, 33), (15, 28)))
            case .note:
                face = box(4, 3.5, 12, 13)
                line = face
                line.addPath(stroke((7, 7.5), (13, 7.5)))
                line.addPath(stroke((7, 10.5), (13, 10.5)))
                line.addPath(stroke((7, 13.5), (10.5, 13.5)))
            case .pause:
                solid = box(5.5, 4.5, 3, 11, 1)
                solid.addPath(box(11.5, 4.5, 3, 11, 1))
            case .play:
                solid = stroke((6, 3.5), (17, 10), (6, 16.5))
                solid.closeSubpath()
            }
            ctx.opacity = 0.18
            ctx.fill(face, with: .foreground)
            ctx.opacity = 1
            ctx.fill(solid, with: .foreground)
            ctx.stroke(line, with: .foreground,
                       style: .init(lineWidth: max(1.25 / scale, 1.5), lineCap: .round, lineJoin: .round))
        }.frame(width: size, height: mark == .arrows ? 2 * size : size)
            .accessibilityHidden(true)
    }
}
