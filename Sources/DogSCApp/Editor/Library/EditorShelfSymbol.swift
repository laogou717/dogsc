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
        let a = min(1, max(0, amount))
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
            // Tuck the back frame inside the same optical bounds as the other tools.
            let offset = a * 0.45
            box(2.1, 6.6 + offset, 15.6, 11.9, 3.4)
            line(5.6, 3.45 - offset, 16.65, 3.45 - offset)
            p.addQuadCurve(to: CGPoint(x: 20.2, y: 7), control: CGPoint(x: 20.2, y: 3.45 - offset))
            p.addLine(to: CGPoint(x: 20.2, y: 14.8))
            let mid = 12.55 + offset
            line(8.45, mid - 1.55, 8.45, mid + 1.55)
            p.addQuadCurve(to: CGPoint(x: 9.15, y: mid + 2.0), control: CGPoint(x: 8.45, y: mid + 2.4))
            p.addLine(to: CGPoint(x: 12, y: mid + 0.48))
            p.addQuadCurve(to: CGPoint(x: 12, y: mid - 0.48), control: CGPoint(x: 12.8, y: mid))
            p.addLine(to: CGPoint(x: 9.15, y: mid - 2.0))
            p.addQuadCurve(to: CGPoint(x: 8.45, y: mid - 1.55), control: CGPoint(x: 8.45, y: mid - 2.4))
            p.closeSubpath()
        case .layers:
            // Round the turns of the folded sheets, including the bottom seams.
            func fold(_ y: CGFloat) {
                p.addLine(to: CGPoint(x: 9.6, y: y + 3.55))
                p.addQuadCurve(to: CGPoint(x: 12.4, y: y + 3.55), control: CGPoint(x: 11, y: y + 4.2))
                p.addLine(to: CGPoint(x: 18.75, y: y + 0.6))
            }
            p.move(to: CGPoint(x: 3.25, y: 7.6))
            fold(7)
            p.addQuadCurve(to: CGPoint(x: 18.75, y: 6.4), control: CGPoint(x: 20.05, y: 7))
            p.addLine(to: CGPoint(x: 12.4, y: 3.45))
            p.addQuadCurve(to: CGPoint(x: 9.6, y: 3.45), control: CGPoint(x: 11, y: 2.8))
            p.addLine(to: CGPoint(x: 3.25, y: 6.4))
            p.addQuadCurve(to: CGPoint(x: 3.25, y: 7.6), control: CGPoint(x: 1.95, y: 7))
            p.closeSubpath()
            for y: CGFloat in [10.95 + a * 0.34, 14.9 + a * 0.68] {
                p.move(to: CGPoint(x: 2.65, y: y + 0.3))
                fold(y)
                p.addLine(to: CGPoint(x: 19.35, y: y + 0.3))
            }
        case .subtitles:
            box(2, 4, 18, 14, 4.35)
            line(5.5, 10, 8.5 + a, 10)
            line(11.95 + a, 10, 16.5, 10)
            line(5.5, 13.8, 11.55 - a, 13.8)
            line(14.85 - a, 13.8, 16.5, 13.8)
        case .sound:
            let lengths: [CGFloat] = [2 + a, 5.1 - a, 8.25 - a * 0.5, 3.8 + a * 2.4, 1.65 + a]
            for (i, h) in lengths.enumerated() {
                let x = CGFloat(3 + 4 * i)
                line(x, 11 - h, x, 11 + h)
            }
        case .movement:
            let k = 3 + a * 0.55
            for x: CGFloat in [-1, 1] {
                for y: CGFloat in [-1, 1] {
                    let dx = 11 + (11 - k) * x, dy = 11 + (11 - k) * y
                    line(dx - 4.1 * x, dy, dx - 2.65 * x, dy)
                    p.addQuadCurve(to: CGPoint(x: dx, y: dy - 2.65 * y), control: CGPoint(x: dx, y: dy))
                    p.addLine(to: CGPoint(x: dx, y: dy - 4.1 * y))
                }
            }
            p.addEllipse(in: CGRect(x: 8 - a / 2, y: 8 - a / 2, width: 6 + a, height: 6 + a))
        case .ai:
            // A pointer and glint echo the live editing cue on the tracks.
            let d = a * 0.85
            func tip(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x + d, y: y - d) }
            p.move(to: tip(4.55, 6.05))
            p.addLine(to: tip(16.15, 10.95))
            p.addQuadCurve(to: tip(16.1, 11.9), control: tip(17.25, 11.55))
            p.addLine(to: tip(12.55, 12.85))
            p.addQuadCurve(to: tip(10.9, 14.5), control: tip(11.25, 13.2))
            p.addLine(to: tip(9.95, 18.05))
            p.addQuadCurve(to: tip(9, 18.1), control: tip(9.6, 19.2))
            p.addLine(to: tip(3.8, 6.8))
            p.addQuadCurve(to: tip(4.55, 6.05), control: tip(3.25, 5.5))
            p.closeSubpath()
            let l = 2.45 + a * 0.45
            line(16.85 - l, 5.1, 16.85 + l, 5.1)
            line(16.85, 5.1 - l, 16.85, 5.1 + l)
        }
        return p.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 22, y: rect.height / 22))
    }
}
