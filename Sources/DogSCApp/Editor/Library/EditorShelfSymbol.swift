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
            // Stacked film frames. Separate the back layer just a little.
            box(2, 6 + a * 0.5, 16, 12, 3)
            line(6, 3.5 - a * 0.5, 17.5, 3.5 - a * 0.5)
            p.addQuadCurve(to: CGPoint(x: 20.5, y: 6.5), control: CGPoint(x: 20.5, y: 3.5 - a * 0.5))
            p.addLine(to: CGPoint(x: 20.5, y: 14))
            line(8.5 + a * 0.5, 10 + a * 0.5, 12 + a * 0.5, 12 + a * 0.5)
            p.addLine(to: CGPoint(x: 8.5 + a * 0.5, y: 14 + a * 0.5))
            p.closeSubpath()
        case .titles:
            let y = 4 - 0.45 * a
            p.move(to: CGPoint(x: 4, y: y + 3))
            p.addLine(to: CGPoint(x: 4, y: y + 1))
            p.addQuadCurve(to: CGPoint(x: 5, y: y), control: CGPoint(x: 4, y: y))
            p.addLine(to: CGPoint(x: 17, y: y))
            p.addQuadCurve(to: CGPoint(x: 18, y: y + 1), control: CGPoint(x: 18, y: y))
            p.addLine(to: CGPoint(x: 18, y: y + 3))
            line(11, y, 11, 18)
            line(8 - a * 0.5, 18, 14 + a * 0.5, 18)
        case .subtitles:
            box(2, 4, 18, 14, 3.5)
            line(5.4, 10.25, 8.6 + a, 10.25)
            line(12 + a, 10.25, 16.6, 10.25)
            line(5.4, 13.8, 12 - a, 13.8)
            line(15 - a, 13.8, 16.6, 13.8)
        case .stickers:
            // A folded corner lifts with the same press as the rail highlight.
            let fold = 12.5 - a
            p.move(to: CGPoint(x: 3.5, y: 8))
            p.addQuadCurve(to: .init(x: 8, y: 3.5), control: .init(x: 3.5, y: 3.5))
            line(8, 3.5, 14, 3.5)
            p.addQuadCurve(to: .init(x: 18.5, y: 8), control: .init(x: 18.5, y: 3.5))
            p.addLine(to: .init(x: 18.5, y: fold))
            p.addQuadCurve(to: .init(x: fold, y: 18.5), control: .init(x: 16.5, y: 16.5))
            p.addLine(to: .init(x: 8, y: 18.5))
            p.addQuadCurve(to: .init(x: 3.5, y: 14), control: .init(x: 3.5, y: 18.5))
            p.addLine(to: .init(x: 3.5, y: 8))
            p.move(to: .init(x: fold, y: 18.5))
            p.addQuadCurve(to: .init(x: 18.5, y: fold), control: .init(x: fold - 0.5, y: fold - 0.5))
        case .sound:
            let lengths: [CGFloat] = [2 + a, 5 - a, 8 + a, 3.5 + a * 2.5, 1.5 + a]
            for (i, h) in lengths.enumerated() {
                let x = CGFloat(3 + 4 * i)
                line(x, 11 - h, x, 11 + h)
            }
        case .ai: break // Uses the shared AI edit sparkle.
        }
        return p.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 22, y: rect.height / 22))
    }
}
