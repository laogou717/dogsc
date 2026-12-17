import AppKit
import SwiftUI

/// One indeterminate progress mark in native and SwiftUI surfaces. Its layer
/// can turn while a project opens without invalidating its parent every frame.
struct ActivityRing: NSViewRepresentable {
    private let diameter: CGFloat
    private let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ diameter: CGFloat = 16, tint: Color = EditorTheme.focus) {
        self.diameter = diameter
        self.tint = tint
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Ring, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }

    func makeNSView(context: Context) -> Ring { Ring() }

    func updateNSView(_ view: Ring, context: Context) {
        view.setAccessibilityLabel(appLocalized("处理中"))
        view.show(color: NSColor(tint), animated: !reduceMotion)
    }

    final class Ring: NSView {
        private let arc = CAShapeLayer()
        private var ink = SkyInk.focus
        private var animated = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            arc.fillColor = nil
            arc.lineWidth = 1.65
            arc.lineCap = .round
            arc.strokeEnd = 0.68
            layer?.addSublayer(arc)
            setAccessibilityElement(true)
            setAccessibilityRole(.progressIndicator)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arc.bounds = bounds
            arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
            CATransaction.commit()
        }

        func show(color: NSColor, animated: Bool) {
            ink = color
            self.animated = animated
            resolveColor()
            syncAnimation()
        }

        func stop() {
            animated = false
            syncAnimation()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncAnimation()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            resolveColor()
        }

        private func resolveColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                arc.strokeColor = ink.cgColor
                CATransaction.commit()
            }
        }

        private func syncAnimation() {
            if !animated || window == nil {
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
}
