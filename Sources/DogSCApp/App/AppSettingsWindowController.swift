import AppKit
import SwiftUI

/// Presents one reusable native settings window regardless of which DogSC
/// surface is active. The app does not own a SwiftUI WindowGroup, so relying on
/// the Settings scene's responder-chain action leaves the standard menu item
/// disabled while the editor's AppKit window is key.
@MainActor
final class AppSettingsWindowController {
    static let preferredSize = NSSize(width: 490, height: 490)
    static let minimumSize = NSSize(width: 462, height: 396)

    /// Fit the display where Settings opens. Opening a detail page never resizes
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
    private var backdrop: SettingsBackdrop?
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
                guard let self, let window = self.controller?.window, let closedWindowID else { return }
                if let owner = window.parent, closedWindowID == ObjectIdentifier(owner) {
                    window.close()
                    return
                }
                guard closedWindowID == ObjectIdentifier(window) else { return }
                self.detach(window)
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

    static func frame(size: NSSize, centeredOn owner: NSRect?, in screen: NSRect) -> NSRect {
        let visible = owner?.intersection(screen) ?? .null
        let bounds = visible.isEmpty ? screen : visible
        let x = min(max((bounds.midX - size.width / 2).rounded(), screen.minX), screen.maxX - size.width)
        let y = min(max((bounds.midY - size.height / 2).rounded(), screen.minY), screen.maxY - size.height)
        return NSRect(origin: .init(x: x, y: y), size: size)
    }

    func show(section: AppSettingsSection? = nil, relativeTo source: NSWindow? = nil) {
        let controller = controller ?? makeController()
        guard let window = controller.window, window.attachedSheet == nil else { return }
        let isOpening = !window.isVisible
        let destination = section ?? .overview
        if navigation.selectedSection != destination {
            navigation.selectedSection = destination
        }
        // The editor may still be activating when its toolbar receives the click.
        let origin = source ?? NSApp.keyWindow ?? NSApp.mainWindow
        let owner = origin === window ? window.parent : origin
        let editor = owner?.identifier == recorderEditorWindowIdentifier && owner?.isVisible == true ? owner : nil
        if RecorderPopoverPresenter.shared.identifier != nil { RecorderPopoverPresenter.shared.dismiss() }
        if let screen = editor?.screen ?? origin?.screen ?? NSScreen.main,
           isOpening || editor !== window.parent || window.screen !== screen || !screen.visibleFrame.intersects(window.frame) {
            detach(window)
            let bounds = screen.visibleFrame
            let size = Self.contentSize(preferred: window.frame.size, available: bounds.size)
            window.contentMinSize = NSSize(width: min(size.width, Self.minimumSize.width),
                                           height: min(size.height, Self.minimumSize.height))
            window.setFrame(Self.frame(size: size, centeredOn: editor?.frame, in: bounds), display: false)
            if let editor, let content = editor.contentView {
                let shade = SettingsBackdrop(frame: content.bounds)
                shade.autoresizingMask = [.width, .height]
                shade.settings = window
                content.addSubview(shade, positioned: .above, relativeTo: nil)
                backdrop = shade
                editor.addChildWindow(window, ordered: .above)
            }
        }
        // AppKit resets a child to its parent's level on attachment. Apply the
        // capture order afterwards, including on repeated visits to About.
        window.level = CaptureWindowLevelPolicy.settingsLevel(among: NSApp.windows)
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

    private func detach(_ window: NSWindow) {
        backdrop?.removeFromSuperview()
        backdrop = nil
        window.parent?.removeChildWindow(window)
    }

    func hideForFirstLaunchGuide() {
        pendingPresentation = nil
        controller?.window?.close()
    }

    func makeController() -> NSWindowController {
        let applicationName = AppIdentity.displayName
        let window = EscapeDismissibleWindow(
            contentRect: NSRect(origin: .zero, size: Self.preferredSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let hostingController = NSHostingController(rootView: AppSettingsView(navigation: navigation) { [weak window] in
            window?.performClose(nil)
        })
        hostingController.sizingOptions = []
        window.identifier = Self.windowIdentifier
        appLocalizeWindowTitle(window, "设置", prefix: applicationName)
        window.contentViewController = hostingController
        window.appearance = nil
        window.backgroundColor = SkyInk.tools
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        // Settings is an explicit user action, not a launch-restorable surface.
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.animationBehavior = .documentWindow
        // show() raises the card only when there are floating capture tools.
        // Never pin it over other apps when switching away.
        window.level = .normal
        window.hidesOnDeactivate = true
        window.contentMinSize = Self.minimumSize
        // Allow the preferences to appear in the editor’s Space, including a
        // full-screen editor, without making the settings window full-screen.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        // Attaching a geometry-driven NSHostingController may replace the
        // original content rect with its 1 pt fitting size. Give the window
        // its own initial size *after* attachment. Subsequent opens preserve
        // the last user size and fit it to the active display in show().
        window.setContentSize(Self.preferredSize)
        window.center()
        return NSWindowController(window: window)
    }
}

/// Dim only the editor that opened the card. A view in its existing content
/// hierarchy keeps the shadow and hit area of the settings window native.
@MainActor
private final class SettingsBackdrop: NSView {
    weak var settings: NSWindow?

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.18).setFill()
        dirtyRect.fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let settings, settings.attachedSheet == nil else { return }
        settings.performClose(nil)
    }
}
