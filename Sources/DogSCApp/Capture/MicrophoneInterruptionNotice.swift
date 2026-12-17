import AppKit
import SwiftUI

/// Show an input failure even when the recorder bar or camera studio is on
/// another display. The take and the foreground app keep running.
@MainActor
final class MicrophoneInterruptionNotice {
    private(set) var panel: NSPanel?

    func show(reason: String) {
        dismiss()
        let card = AppDialog(title: "麦克风录音已中断",
            message: appLocalized("画面仍在录制。从中断处开始，后续讲话不会录入。") + "\n" + reason,
            symbol: "mic.slash", actions: [.init(id: "dismiss", title: "知道了", role: .primary)])
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        let view = NSHostingView(rootView: AppDialogCard(dialog: card, input: AppDialogInput(""), width: 340,
            respond: { [weak self] _ in self?.dismiss() }))
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        AppWindowSurface.clip(view, radius: EditorInterfaceRadius.floating)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - 32))
        }
        self.panel = panel
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.invalidateShadow()
        NSAccessibility.post(element: view, notification: .announcementRequested,
            userInfo: [.announcement: appLocalized(card.title), .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func dismiss() {
        panel?.close()
        panel = nil
    }
}
