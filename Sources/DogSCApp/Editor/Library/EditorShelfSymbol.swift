import SwiftUI

/// Each tool uses the same 22-point grid and rounded nib. The small movement
/// describes the operation, leaving every symbol legible while at rest.
struct EditorShelfSymbol: Shape {
    let shelf: EditorLibraryPanel.Page
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let a = amount
        var p = Path()
        func line(_ x: CGFloat, _ y: CGFloat, _ x1: CGFloat, _ y1: CGFloat) {
            p.move(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x1, y: y1))
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) {
            p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h),
                             cornerSize: CGSize(width: r, height: r), style: .continuous)
        }
        switch shelf {
        case .media:
            // Stacked film frames. Separate the back layer just a little.
            box(2, 6 + a * 0.5, 16, 12, 3)
            line(6, 3.5 - a * 0.5, 17.5, 3.5 - a * 0.5)
            p.addQuadCurve(to: CGPoint(x: 20.5, y: 6.5), control: CGPoint(x: 20.5, y: 3.5 - a * 0.5))
            p.addLine(to: CGPoint(x: 20.5, y: 14))
            line(8.5 + a * 0.5, 10 + a * 0.5, 12 + a * 0.5, 12 + a * 0.5)
            p.addLine(to: CGPoint(x: 8.5 + a * 0.5, y: 14 + a * 0.5))
            p.closeSubpath()
        case .layers:
            line(2, 7, 11, 2.5)
            p.addLine(to: CGPoint(x: 20, y: 7))
            p.addLine(to: CGPoint(x: 11, y: 11.5))
            p.closeSubpath()
            for y: CGFloat in [11, 15] {
                line(2, y + a * 0.9, 11, y + 4.5 + a * 0.9)
                p.addLine(to: CGPoint(x: 20, y: y + a * 0.9))
            }
        case .subtitles:
            box(2, 4, 18, 14, 3.5)
            line(5.4, 10.25, 8.6 + a, 10.25)
            line(12 + a, 10.25, 16.6, 10.25)
            line(5.4, 13.8, 12 - a, 13.8)
            line(15 - a, 13.8, 16.6, 13.8)
        case .sound:
            let lengths: [CGFloat] = [2 + a, 5 - a, 8 + a, 3.5 + a * 2.5, 1.5 + a]
            for (i, h) in lengths.enumerated() {
                let x = CGFloat(3 + 4 * i)
                line(x, 11 - h, x, 11 + h)
            }
        case .movement:
            let k = 3 + a * 1.2
            for x: CGFloat in [-1, 1] {
                for y: CGFloat in [-1, 1] {
                    let dx = 11 + (11 - k) * x, dy = 11 + (11 - k) * y
                    line(dx - 4 * x, dy, dx - 2 * x, dy)
                    p.addQuadCurve(to: CGPoint(x: dx, y: dy - 2 * y), control: CGPoint(x: dx, y: dy))
                    p.addLine(to: CGPoint(x: dx, y: dy - 4 * y))
                }
            }
            p.addEllipse(in: CGRect(x: 8 - a / 2, y: 8 - a / 2, width: 6 + a, height: 6 + a))
        case .ai:
            // A pointer and glint echo the live editing cue on the tracks.
            let d = a * 1.25
            line(3.5 + d, 5.5 - d, 9.5 + d, 19 - d)
            p.addLine(to: CGPoint(x: 11 + d, y: 13 - d))
            p.addLine(to: CGPoint(x: 17 + d, y: 11.5 - d))
            p.closeSubpath()
            let l = 2.6 + a * 0.65
            line(16.8 - l, 5, 16.8 + l, 5)
            line(16.8, 5 - l, 16.8, 5 + l)
        }
        return p.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 22, y: rect.height / 22))
    }
}
