import AppKit
import SwiftUI

/// Presents one reusable native settings window regardless of which DogSC
/// surface is active. The app does not own a SwiftUI WindowGroup, so relying on
/// the Settings scene's responder-chain action leaves the standard menu item
/// disabled while the editor's AppKit window is key.
@MainActor
final class AppSettingsWindowController {
    static let preferredSize = NSSize(width: 896, height: 668)
    static let minimumSize = NSSize(width: 700, height: 432)

    /// Fit the display where Settings opens. A tab change never resizes
    /// the window or restarts the layout of a page already in motion.
    static func contentSize(preferred: NSSize, available: NSSize) -> NSSize {
        func fitted(_ value: CGFloat, _ minimum: CGFloat, _ limit: CGFloat) -> CGFloat {
            min(max(value, minimum), max(minimum, limit - 48), limit)
        }
        return NSSize(width: fitted(preferred.width, minimumSize.width, available.width),
                      height: fitted(preferred.height, minimumSize.height, available.height))
    }

    static let windowIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.settings-window"
    )

    static let shared = AppSettingsWindowController()

    private var controller: NSWindowController?
    private let navigation = AppSettingsNavigation()
    private var activationObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    private var clearsInitialFocus = false
    private var presentationRequest = 0
    private var pendingPresentation: Int?
    private lazy var permissionAssistant = PermissionDragAssistantWindowController(
        isGranted: { kind in
            switch kind {
            case .screenRecording: CGPreflightScreenCaptureAccess()
            case .accessibility: AXIsProcessTrusted()
            }
        },
        onReturn: { [weak self] in self?.show(section: .permissions) },
        onNext: { [weak self] kind in self?.openPrivacySettings(kind.settingsSection) },
        onAccepted: { [weak self] in
            self?.controller?.window?.orderBack(nil)
            PermissionDragAssistantWindowController.activateSystemSettings()
        }
    )

    /// Opening Privacy from an existing project must not reset recording,
    /// replay onboarding or bring the welcome window in front of the user.
    @discardableResult
    func openPrivacySettings(_ section: String) -> Bool {
        permissionAssistant.hide()
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)"),
              NSWorkspace.shared.open(url) else { return false }
        if let permission = RequiredRecordingPermissionKind.allCases.first(where: { $0.settingsSection == section }) {
            permissionAssistant.show(permission)
        }
        return true
    }


    private init() {
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let closedWindowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let window = self.controller?.window,
                      closedWindowID == ObjectIdentifier(window) else { return }
                self.permissionAssistant.hide()
                self.pendingPresentation = nil
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let request = self.pendingPresentation else { return }
                self.finishPresentation(request: request)
            }
        }
    }

    private func finishPresentation(request: Int) {
        // Activation and the menu's dismissal are separate AppKit events.
        // Finish after both, without a guessed delay or a floating window level.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingPresentation == request, NSApp.isActive,
                  let window = self.controller?.window else { return }
            self.pendingPresentation = nil
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            if self.clearsInitialFocus { window.makeFirstResponder(nil) }
            self.clearsInitialFocus = false
        }
    }

    func show(section: AppSettingsSection? = nil, relativeTo source: NSWindow? = nil) {
        if let section { navigation.selectedSection = section }
        // A click that activates the editor can arrive before AppKit has
        // moved its key window to the editor's display.
        let screen = source?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        let controller = controller ?? makeController()
        let isOpening = controller.window?.isVisible != true
        if let window = controller.window, let screen,
           isOpening || window.screen !== screen || !screen.visibleFrame.intersects(window.frame) {
            let bounds = screen.visibleFrame
            let size = Self.contentSize(preferred: window.frame.size, available: bounds.size)
            window.contentMinSize = NSSize(width: min(size.width, Self.minimumSize.width),
                                           height: min(size.height, Self.minimumSize.height))
            let target = NSRect(x: (bounds.midX - size.width / 2).rounded(),
                                y: (bounds.midY - size.height / 2).rounded(),
                                width: size.width, height: size.height)
            window.setFrame(target, display: false)
        }
        self.controller = controller
        presentationRequest += 1
        let request = presentationRequest
        pendingPresentation = request
        clearsInitialFocus = isOpening
        controller.showWindow(nil)
        if isOpening { controller.window?.makeFirstResponder(nil) }
        NSApplication.shared.activate(ignoringOtherApps: true)
        finishPresentation(request: request)
    }

    func hideForFirstLaunchGuide() {
        pendingPresentation = nil
        controller?.window?.orderOut(nil)
    }

    func makeController() -> NSWindowController {
        let applicationName = AppIdentity.displayName
        let window = EscapeDismissibleWindow(
            contentRect: NSRect(origin: .zero, size: Self.preferredSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let hostingController = NSHostingController(rootView: AppSettingsView(navigation: navigation))
        hostingController.sizingOptions = []
        window.identifier = Self.windowIdentifier
        appLocalizeWindowTitle(window, "设置", prefix: applicationName)
        window.contentViewController = hostingController
        window.appearance = nil
        window.backgroundColor = SkyInk.page
        window.isOpaque = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        // Settings is an explicit user action, not a launch-restorable surface.
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.animationBehavior = .documentWindow
        // Settings follows ordinary app-window ordering. It must not pin
        // itself above the desktop or other apps when the user switches away.
        window.level = .normal
        window.hidesOnDeactivate = true
        window.contentMinSize = Self.minimumSize
        // Allow the preferences to appear in the editor’s Space, including a
        // full-screen editor, without making the settings window full-screen.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        // Attaching a geometry-driven NSHostingController may replace the
        // original content rect with its 1 pt fitting size. Give the window
        // its own initial size *after* attachment. Subsequent opens preserve
        // the last user size and fit it to the active display in show().
        window.setContentSize(Self.preferredSize)
        window.center()
        return NSWindowController(window: window)
    }
}
