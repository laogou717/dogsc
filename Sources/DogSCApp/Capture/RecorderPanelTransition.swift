import AppKit
import QuartzCore

/// One owner for recorder-window opacity. A cancelled fade may finish late,
/// but only the latest visibility request can order the window out.
@MainActor
final class RecorderPanelTransition {
    private var revision: UInt64 = 0
    private var wantsVisible = false

    func show(_ window: RecorderPanel, animated: Bool) {
        guard !wantsVisible || !window.isVisible else { return }
        revision &+= 1
        wantsVisible = true
        // The window now fits the controls, including while resizing. The
        // first click must work even when no global mouse move preceded it.
        window.ignoresMouseEvents = false
        if !window.isVisible { window.alphaValue = animated ? 0 : 1 }
        window.orderFrontRegardless()
        // Showing the same setup view again need not cause a SwiftUI update,
        // a move or an occlusion notification. Restore its child explicitly.
        window.editorShortcut?.schedule()
        animate(window, to: 1, animated: animated)
    }

    func hide(_ window: RecorderPanel, animated: Bool) {
        window.ignoresMouseEvents = true
        window.editorShortcut?.schedule()
        guard wantsVisible || !animated else { return }
        revision &+= 1
        wantsVisible = false
        let retiringRevision = revision
        guard animated, window.isVisible else {
            window.orderOut(nil)
            window.alphaValue = 1
            return
        }
        animate(window, to: 0, animated: true) { [weak self, weak window] in
            guard let self, let window,
                  revision == retiringRevision, !wantsVisible else { return }
            window.orderOut(nil)
            window.alphaValue = 1
        }
    }

    private func animate(
        _ window: NSWindow,
        to opacity: CGFloat,
        animated: Bool,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        NSAnimationContext.runAnimationGroup { context in
            // Reduced motion keeps a brief fade, with no window movement.
            context.duration = animated
                ? (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.10 : 0.18)
                : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = opacity
        } completionHandler: {
            MainActor.assumeIsolated { completion?() }
        }
    }
}
