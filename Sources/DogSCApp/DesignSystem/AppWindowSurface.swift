import AppKit
import QuartzCore

@MainActor
enum AppWindowSurface {
    static func clip(_ view: NSView, radius: CGFloat) {
        view.wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer?.cornerRadius = min(radius, min(view.bounds.width, view.bounds.height) / 2)
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        CATransaction.commit()
    }
}
