import AppKit
import SwiftUI

/// Core Animation keeps this small arc turning while the first frame of a
/// project is being laid out. The rest of the button stays perfectly still.
struct ActivityRing: NSViewRepresentable {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    final class Ring: NSView {
        let arc = CAShapeLayer()

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arc.bounds = bounds
            arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> Ring {
        let view = Ring()
        view.wantsLayer = true
        view.arc.fillColor = nil
        view.arc.lineWidth = 1.65
        view.arc.lineCap = .round
        view.arc.strokeEnd = 0.68
        view.layer?.addSublayer(view.arc)
        return view
    }

    func updateNSView(_ view: Ring, context: Context) {
        let arc = view.arc
        arc.strokeColor = NSColor(tint).cgColor
        if reduceMotion {
            arc.removeAnimation(forKey: "turn")
        } else if arc.animation(forKey: "turn") == nil {
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = 0.85
            turn.repeatCount = .infinity
            arc.add(turn, forKey: "turn")
        }
    }
}
