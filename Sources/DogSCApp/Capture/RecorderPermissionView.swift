import AppKit
import SwiftUI

let permissionOnboardingWindowIdentifier = NSUserInterfaceItemIdentifier(
    "cn.laogou.dogsc.permission-onboarding"
)

enum RequiredRecordingPermissionKind: String, CaseIterable, Identifiable, Sendable {
    case screenRecording
    case accessibility

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenRecording: appLocalized("屏幕录制")
        case .accessibility: appLocalized("辅助功能")
        }
    }

    var purpose: String {
        switch self {
        case .screenRecording: appLocalized("录制屏幕、窗口或区域")
        case .accessibility: appLocalized("记录鼠标移动与点击")
        }
    }

    var systemImage: String {
        switch self {
        case .screenRecording: "display"
        case .accessibility: "accessibility"
        }
    }

    var settingsSection: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        }
    }

    var settingsListName: String {
        switch self {
        case .screenRecording: appLocalized("屏幕与系统音频录制")
        case .accessibility: appLocalized("辅助功能")
        }
    }

    @MainActor
    func isGranted(in model: AppModel) -> Bool {
        switch self {
        case .screenRecording: model.hasScreenRecordingPermissionForOnboarding
        case .accessibility: model.hasAccessibilityPermission
        }
    }
}

@MainActor
final class RequiredPermissionWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let presentation: PermissionOnboardingPresentation
    private let hostingController: NSHostingController<RequiredRecordingPermissionView>
    private let windowController: NSWindowController
    private lazy var introduction = FirstLaunchIntroduction(presentation: presentation)
    private lazy var dragAssistant = PermissionDragAssistantWindowController(
        isGranted: { [weak model] permission in model.map { permission.isGranted(in: $0) } ?? false },
        onReturn: { [weak self] in self?.bringToFront() },
        onNext: { [weak self] in self?.openSettings($0) },
        onAccepted: { [weak self] in self?.yieldToSystemSettingsAuthorization() }
    )
    private var hasPositionedWindow = false
    private let opacity = WindowDissolve()
    enum Visit {
        case home, opening, guide

        var isReview: Bool { self != .home }
        var startsTour: Bool { self == .guide }
    }
    private var visit: Visit?
    private var isManualPresentation: Bool { visit?.isReview == true }

    init(model: AppModel) {
        self.model = model
        let presentation = PermissionOnboardingPresentation()
        self.presentation = presentation
        hostingController = NSHostingController(
            rootView: RequiredRecordingPermissionView(model: model, presentation: presentation)
        )
        let window = EscapeDismissibleWindow(
            contentRect: NSRect(origin: .zero, size: PermissionOnboardingStyle.size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        windowController = NSWindowController(window: window)
        super.init()
        window.identifier = permissionOnboardingWindowIdentifier
        appLocalizeWindowTitle(window, "开始使用 %@", arguments: [AppIdentity.displayName])
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.animationBehavior = .none
        window.appearance = nil
        window.backgroundColor = PermissionOnboardingStyle.background
        window.isOpaque = false
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.setFrame(NSRect(origin: .zero, size: PermissionOnboardingStyle.size), display: false)
        window.delegate = self
        window.standardWindowButton(.zoomButton)?.isHidden = true
        configurePage()
    }

    var isVisible: Bool { introduction.isPresenting || windowController.window?.isVisible == true }
    var isOnWelcomePage: Bool { isVisible && !opacity.isLeaving }
    /// A normal visit ends when a project or the camera studio takes
    /// over. A replay floats over the existing workspace until dismissed.
    var isManualGuideActive: Bool {
        isManualPresentation || (visit == .home && model.phase == .setup && !model.cameraStudioIsPresented)
    }

    /// A file opened from a menu can replace a guide preview. Finish the
    /// preview without replaying the lessons over a newly selected project.
    func dismissForProject() {
        guard visit != nil else { return }
        visit = nil
        hide(animated: true)
        configurePage()
    }

    func dismissHomeForRecording() {
        guard visit == .home, !model.showsRequiredPermissionGate else { return }
        dismissForProject()
    }

    func reportOpeningError(for url: URL, message: String) -> Bool {
        guard windowController.window?.isVisible == true, !opacity.isLeaving else { return false }
        presentation.showsSteps = false
        presentation.openError = .init(name: url.deletingPathExtension().lastPathComponent, message: message)
        model.refreshRecentProjects()
        return true
    }

    func present() {
        if opacity.isLeaving { opacity.complete() }
        guard let window = windowController.window else { return }
        guard !isVisible else { return }
        if !hasPositionedWindow {
            positionAtVisualCenter(window)
            hasPositionedWindow = true
        }
        let shouldPlay = !UserDefaults.standard.bool(forKey: FirstLaunchIntroduction.seenKey)
            && !model.hasCompletedRequiredPermissionOnboarding
        presentation.showsAccess = !shouldPlay
        presentation.showsSteps = false
        presentation.lastSettings = nil
        show(window, playIntroduction: shouldPlay)
    }

    func setOpeningProject(_ opening: Bool) {
        if opening && isManualPresentation {
            visit = .home
            configurePage()
        }
        if presentation.isOpeningProject != opening { presentation.isOpeningProject = opening }
    }

    func hide(animated: Bool = false) {
        if opacity.isLeaving { return }
        // Permission refreshes alone must not close the home or replay page.
        if isManualGuideActive, model.phase == .setup || model.phase == .editor { return }
        if visit != nil {
            visit = nil
            configurePage()
        }
        FirstUseTourController.setPermissionIntroActive(false)
        FirstUseTourController.controller(for: .permissions).suspend()
        introduction.cancel()
        presentation.isTourReady = false
        dragAssistant.hide()
        if let window = windowController.window, window.isVisible {
            opacity.run(window, .leave, animated: animated) { [weak self] in
                self?.setOpeningProject(false)
            }
        }
        FirstUseTourController.setPermissionPagePresented(false)
    }

    func bringToFront() {
        guard !introduction.isPresenting else { return }
        guard let window = windowController.window else { return }
        if !hasPositionedWindow {
            positionAtVisualCenter(window)
            hasPositionedWindow = true
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        clearAutomaticControlFocus(in: window)
    }

    func showDragAssistant(for permission: RequiredRecordingPermissionKind) {
        FirstUseTourController.controller(for: .permissions).suspend()
        introduction.cancel()
        windowController.window?.orderBack(nil)
        dragAssistant.show(permission)
    }

    /// A real guide preview, without resetting TCC or replacing the project.
    func presentManually(_ destination: Visit) {
        guard model.phase == .setup || model.phase == .editor,
              let window = windowController.window, !introduction.isPresenting else { return }
        visit = destination
        if !destination.isReview { model.refreshRecentProjects() }
        presentation.showsAccess = false
        presentation.showsSteps = false
        presentation.lastSettings = nil
        FirstUseTourController.setPermissionPagePresented(true)
        FirstUseTourController.controller(for: .recorder).suspend()
        FirstUseTourController.controller(for: .editor).suspend()
        if destination.startsTour { FirstUseTourController.controller(for: .permissions).prepareReplay() }
        configurePage()
        positionAtVisualCenter(window)
        hasPositionedWindow = true
        if window.isMiniaturized { window.deminiaturize(nil) }
        show(window, playIntroduction: destination.isReview)
    }

    private func show(_ window: NSWindow, playIntroduction: Bool) {
        setOpeningProject(false)
        presentation.openError = nil
        FirstUseTourController.setPermissionPagePresented(true)
        NSApp.activate(ignoringOtherApps: true)
        presentation.isTourReady = false
        opacity.complete()
        if playIntroduction {
            FirstUseTourController.setPermissionIntroActive(true)
            introduction.play(over: window, markSeen: visit != .opening) { [weak self, weak window] in
                guard let self, let window, window.isVisible else { return }
                self.clearAutomaticControlFocus(in: window)
                self.presentation.isTourReady = true
                FirstUseTourController.setPermissionIntroActive(false)
                if self.visit != .opening {
                    FirstUseTourController.controller(for: .permissions).resumeImmediately(handedOffFromIntro: true)
                }
            }
        } else {
            opacity.run(window, .enter)
            clearAutomaticControlFocus(in: window)
            presentation.isTourReady = true
            FirstUseTourController.setPermissionIntroActive(false)
            FirstUseTourController.controller(for: .permissions).resumeImmediately(handedOffFromIntro: false)
        }
    }

    private func configurePage() {
        FirstUseTourController.controller(for: .permissions).configurePermissions(
            access: model.permissionTourAccess, isReview: isManualPresentation,
            openSettings: { [weak self] step in
                guard let self else { return }
                self.openSettings(step == .screen ? .screenRecording : .accessibility)
            },
            onContinue: { [weak self] in self?.completePage() },
            refresh: { [weak model] in
                guard let model else { return .init(screen: false, accessibility: false) }
                if model.phase == .setup {
                    await model.verifyRequiredRecordingPermissions()
                    // Coalesce with the page/activation check already in flight
                    // instead of briefly restoring a stale spotlight on return.
                    while model.isCheckingRequiredPermissions, !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(50)) }
                        catch { break }
                    }
                } else {
                    model.refreshRequiredRecordingPermissions()
                }
                return model.permissionTourAccess
            }
        )
        hostingController.rootView = RequiredRecordingPermissionView(
            model: model, presentation: presentation, isReview: isManualPresentation,
            onContinue: { [weak self] in self?.completePage() },
            onOpenSettings: { [weak self] permission in self?.openSettings(permission) },
            onReplay: { [weak self] in
                guard let self, let window = self.windowController.window, !self.introduction.isPresenting else { return }
                self.dragAssistant.hide()
                self.presentation.showsAccess = false
                self.presentation.showsSteps = false
                self.show(window, playIntroduction: true)
            },
            onLeaveReview: { [weak self] in self?.windowController.window?.performClose(nil) }
        )
    }

    private func completePage() {
        guard model.hasRequiredRecordingPermissions else { return }
        let wasReview = isManualPresentation
        FirstUseTourController.controller(for: .permissions).completePermissions()
        visit = nil
        if model.showsRequiredPermissionGate { model.finishRequiredPermissionOnboarding() }
        hide(animated: true)
        configurePage()
        WindowCoordinator.resumeWorkspaceAfterPermissionGuide(replay: wasReview)
    }

    private func openSettings(_ permission: RequiredRecordingPermissionKind) {
        presentation.lastSettings = permission
        introduction.cancel()
        let opened: Bool
        if model.phase == .setup {
            opened = model.openRequiredPermissionSettings(permission)
        } else if isManualPresentation,
                  let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsSection)") {
            opened = NSWorkspace.shared.open(url)
            if opened { showDragAssistant(for: permission) }
        } else { return }
        guard opened else {
            dragAssistant.hide()
            presentation.showsSteps = false
            presentation.settingsUnavailable = true
            bringToFront()
            return
        }
        FirstUseTourController.controller(for: .permissions).beginPermissionSettings(
            permission == .screenRecording ? .screen : .accessibility
        )
    }

    /// Once System Settings accepts the dragged app, it may immediately show
    /// an administrator-password sheet. Leaving DogSC's onboarding window at
    /// the front makes that secure field reject typing with the system alert
    /// sound. Put the onboarding window behind the active settings window and
    /// explicitly hand activation back to System Settings. The permission
    /// poll keeps running, but only updates readiness. Returning to DogSC
    /// restores the next required step; Continue owns the workspace handoff.
    private func yieldToSystemSettingsAuthorization() {
        windowController.window?.orderBack(nil)
        PermissionDragAssistantWindowController.activateSystemSettings()
    }

    private func positionAtVisualCenter(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? window.screen
            ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else {
            window.center()
            return
        }
        let scale = DogLanding.scale(in: visibleFrame.insetBy(dx: 12, dy: 12).size)
        var frame = NSRect(origin: .zero, size: NSSize(width: DogLanding.card.width * scale,
                                                        height: DogLanding.card.height * scale))
        frame.origin = NSPoint(
            x: visibleFrame.midX - frame.width / 2,
            y: visibleFrame.midY - frame.height / 2
        )
        window.setFrame(frame.integral, display: false)
    }

    private func clearAutomaticControlFocus(in window: NSWindow) {
        window.makeFirstResponder(nil)
        // SwiftUI may propose its first button once more after the hosting view
        // completes the first layout pass. Clear that automatic proposal only;
        // a later Tab press can still focus controls normally.
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isKeyWindow else { return }
            window.makeFirstResponder(nil)
        }
    }

    func refreshDragAssistantState() {
        dragAssistant.refresh()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // The user has returned to the permission page. Retain tour progress,
        // but remove the helper belonging to the System Settings visit.
        dragAssistant.hide()
    }

    func shutdown() {
        opacity.cancel()
        FirstUseTourController.setPermissionIntroActive(false)
        FirstUseTourController.controller(for: .permissions).suspend()
        introduction.cancel()
        presentation.isTourReady = false
        dragAssistant.shutdown()
        windowController.window?.orderOut(nil)
        windowController.window?.contentViewController = nil
        windowController.close()
    }

    func windowWillClose(_ notification: Notification) {
        let resume = visit != nil
        FirstUseTourController.setPermissionIntroActive(false)
        FirstUseTourController.controller(for: .permissions).suspend()
        introduction.cancel()
        presentation.isTourReady = false
        dragAssistant.hide()
        visit = nil
        configurePage()
        FirstUseTourController.setPermissionPagePresented(false)
        if resume { WindowCoordinator.resumeWorkspaceAfterPermissionGuide(replay: false) }
    }
}

@MainActor
final class PermissionDragAssistantWindowController {
    private let isGranted: (RequiredRecordingPermissionKind) -> Bool
    private let onReturn: () -> Void
    private let onNext: (RequiredRecordingPermissionKind) -> Void
    private let onAccepted: () -> Void
    private var strip: PermissionStripModel?
    private var panel: NSPanel?
    private var follow: Task<Void, Never>?
    private var seen = false
    private var absence = PermissionStripAbsence()

    init(isGranted: @escaping (RequiredRecordingPermissionKind) -> Bool, onReturn: @escaping () -> Void,
         onNext: @escaping (RequiredRecordingPermissionKind) -> Void, onAccepted: @escaping () -> Void) {
        self.isGranted = isGranted
        self.onReturn = onReturn
        self.onNext = onNext
        self.onAccepted = onAccepted
    }

    func show(_ permission: RequiredRecordingPermissionKind) {
        hide()
        let strip = PermissionStripModel(permission, url: Bundle.main.bundleURL)
        self.strip = strip
        strip.onReturn = { [weak self] in
            self?.hide()
            self?.onReturn()
        }
        strip.onNext = onNext
        strip.onAccepted = onAccepted
        refresh()
        follow = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.updatePosition()
                do { try await Task.sleep(for: .milliseconds(self?.panel?.isVisible == true ? 135 : 300)) } catch { return }
            }
        }
    }

    func refresh() {
        guard let strip, !strip.held else { return }
        let granted = isGranted(strip.permission)
        let next = RequiredRecordingPermissionKind.allCases.first { $0 != strip.permission && !isGranted($0) }
        if strip.other != next { strip.other = next }
        if strip.ready != granted { strip.ready = granted }
    }

    func hide() {
        follow?.cancel()
        follow = nil
        strip = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        seen = false
        absence = PermissionStripAbsence()
    }

    func shutdown() { hide() }

    private func updatePosition() {
        guard let strip, !strip.held else { return }
        let foreground = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let inSettings = foreground == "com.apple.systempreferences"
        guard inSettings,
              let bounds = Self.systemSettingsWindowFrame(),
              let display = Self.screen(containingMostOf: bounds) else {
            // Hide above authentication sheets or other applications. Never
            // make DogSC key in response to a background permission poll.
            panel?.orderOut(nil)
            let returned = inSettings || foreground == Bundle.main.bundleIdentifier
            if absence.expired(at: ProcessInfo.processInfo.systemUptime, wasVisible: seen, returned: returned) {
                hide()
            }
            return
        }
        seen = true
        absence = PermissionStripAbsence()
        refresh()
        let dock = PermissionStripPlacement.beside(bounds, in: display.visibleFrame)
        if dock.vertical != strip.vertical { strip.vertical = dock.vertical }
        let panel = panel ?? makePanel(strip: strip, frame: dock.frame)
        if panel.frame.size != dock.frame.size {
            panel.setFrame(dock.frame, display: false)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            panel.invalidateShadow()
        } else if panel.frame.origin != dock.frame.origin {
            panel.setFrameOrigin(dock.frame.origin)
        }
        if !panel.isVisible {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.orderFrontRegardless()
        }
    }

    private func makePanel(strip: PermissionStripModel, frame: CGRect) -> NSPanel {
        let host = PermissionStripHost(rootView: PermissionDragAssistantView(strip: strip))
        host.sizingOptions = []
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.identifier = .init("dogsc.permission.strip")
        panel.title = appLocalized("授权引导")
        panel.animationBehavior = .none
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = host
        self.panel = panel
        return panel
    }

    static func activateSystemSettings() {
        guard let application = systemSettingsApplication() else { return }
        application.activate(options: [.activateAllWindows])
    }

    private static func systemSettingsApplication() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.apple.systempreferences"
        })
    }

    private static func systemSettingsWindowFrame() -> NSRect? {
        guard let application = systemSettingsApplication(),
        let windowInfo = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let candidate = windowInfo.compactMap { info -> CGRect? in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                    == application.processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width >= 480,
                  frame.height >= 320 else { return nil }
            return frame
        }
        .max { lhs, rhs in
            lhs.width * lhs.height < rhs.width * rhs.height
        }
        guard let candidate else { return nil }

        // CGWindow bounds use a top-left global origin; AppKit windows use a
        // bottom-left origin. The primary display's top edge is their bridge.
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return NSRect(
            x: candidate.minX,
            y: primaryTop - candidate.maxY,
            width: candidate.width,
            height: candidate.height
        ).integral
    }

    private static func screen(containingMostOf frame: NSRect) -> NSScreen? {
        NSScreen.screens.max { lhs, rhs in
            lhs.frame.intersection(frame).width * lhs.frame.intersection(frame).height
                < rhs.frame.intersection(frame).width * rhs.frame.intersection(frame).height
        }
    }
}
