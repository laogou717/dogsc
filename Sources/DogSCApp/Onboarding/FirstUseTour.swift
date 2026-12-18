import AppKit
import Combine
import SwiftUI

enum FirstUseTourKind: String, CaseIterable {
    case permissions, recorder, editor

    var steps: [FirstUseTourStep] {
        switch self {
        case .permissions:
            [
                .init("permission.screen", "先允许录制屏幕", "打开系统设置，允许 DogSC 录制屏幕。返回后会自动检查。", "display"),
                .init("permission.pointer", "让鼠标动作被记录", "辅助功能用于记录鼠标移动与点击。设置列表里没有 DogSC 时，把下方悬浮条中的图标拖进去，再打开开关。", "cursorarrow"),
                .init("permission.finish", "授权已完成", "屏幕录制与辅助功能已就绪。进入后即可选择录制范围；摄像头和麦克风仍在启用时授权。", "checkmark.circle")
            ]
        case .recorder:
            [
                .init("recorder.source", "先选录制范围", "点按或滚动切换模式。选「窗口」或「区域」时，点蓝色录制键再选择范围。拖动右侧手柄可移动录制条。", "viewfinder"),
                .init("recorder.inputs", "选好声音和镜头", "点麦克风查看音量。旁边可调摄像头和声音。切到「相机」模式，后两项改为镜像和美颜。", "mic"),
                .init("recorder.save", "准备好就开始", "在「···」里调整倒计时、画质和保存位置。点蓝色圆键开始录制。「相机」模式先点箭头预览，再录制。", "folder")
            ]
        case .editor:
            [
                .init("editor.library", "把素材放进时间线", "从左侧导入素材，双击插入或拖到目标位置。点按当前栏目可以收起面板。", "square.grid.2x2", side: .right),
                .init("editor.canvasbar", "在监视器里调整构图", "拖动画面里的镜头或图层调整位置。在进度条下方更改全片比例，点裁剪后拖动边角，回车完成。", "play.rectangle"),
                .init("editor.inspector", "看清正在调整的范围", "选中画面段，切到「画布」调整这一段的背景和边距。画布比例会应用到全片。", "slider.horizontal.3", side: .left),
                .init("editor.timeline", "安排片段的顺序", "拖动片段重新排序，拖两端修剪。点时间尺定位播放头，空格播放或暂停。", "film", side: .above),
                .init("editor.cuts", "留下需要的部分", "S 在播放头切开，D 删除选中内容。Q 向前修剪，W 向后修剪。按 ⌘Z 撤销。", "scissors", side: .above),
                .init(ExportPreferencesIntroduction.target, "提前准备导出", "在这里设置画质和编码，查看预渲染进度。可存为新项目的默认值，也可直接导出。", "bolt.circle"),
                .init("editor.export", "保存成片", "选择文件名和保存位置。剪辑会保存在项目里，导出的视频可以单独分享。", "square.and.arrow.up")
            ]
        }
    }
}

/// A single feature reminder for people who finished the editor tour before
/// this control existed. Never reset the user's other onboarding choices.
enum ExportPreferencesIntroduction {
    static let target = "editor.export.preferences"
    static let seenKey = "onboarding.editor.exportPreferences.v1.seen"

    static func needsHint(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "onboarding.tour.editor.completed") && !defaults.bool(forKey: seenKey)
    }

    static func markSeen(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: seenKey)
    }
}

struct FirstUseTourStep {
    enum Side { case below, above, left, right }
    let target: String
    let title: String
    let detail: String
    let symbol: String
    var side: Side

    init(_ target: String, _ title: String, _ detail: String, _ symbol: String, side: Side = .below) {
        self.target = target; self.title = title; self.detail = detail; self.symbol = symbol; self.side = side
    }
}

extension View {
    func firstUseTourTarget(_ target: String, in kind: FirstUseTourKind, highlight: FirstUseTourHighlight) -> some View {
        background(FirstUseTourBridge(kind: kind, target: target, enabled: true, highlight: highlight).allowsHitTesting(false))
    }

    func firstUseTour(_ kind: FirstUseTourKind, enabled: Bool = true) -> some View {
        // Share the window's real silhouette, including native title bar
        // corners and full screen. Only the help card needs its own panel.
        overlay {
            FirstUseTourBridge(kind: kind, target: nil, enabled: enabled)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Anchors follow the live controls' layout, including resizing and display moves.
/// They do not publish into AppModel or the editor render/timeline state.
private struct FirstUseTourBridge: NSViewRepresentable {
    let kind: FirstUseTourKind
    let target: String?
    let enabled: Bool
    var highlight = FirstUseTourHighlight.rounded(0)

    func makeNSView(context: Context) -> FirstUseTourAnchorView {
        FirstUseTourAnchorView(kind: kind, target: target)
    }
    func updateNSView(_ view: FirstUseTourAnchorView, context: Context) {
        view.enabled = enabled
        view.highlight = highlight
        view.refresh()
    }
    static func dismantleNSView(_ view: FirstUseTourAnchorView, coordinator: Void) {
        FirstUseTourController.controller(for: view.kind).detach(view)
    }
}

private final class FirstUseTourAnchorView: NSView {
    let kind: FirstUseTourKind
    let target: String?
    var enabled = true
    var highlight = FirstUseTourHighlight.rounded(0)
    private var lastHighlight: FirstUseTourHighlight?
    private var lastWindowNumber: Int?
    private var lastRect = CGRect.null
    private var lastEnabled: Bool?
    init(kind: FirstUseTourKind, target: String?) {
        self.kind = kind; self.target = target
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
    override func layout() { super.layout(); refresh() }
    func refresh() {
        let rect = convert(bounds, to: nil)
        guard lastWindowNumber != window?.windowNumber || lastRect != rect || lastEnabled != enabled || lastHighlight != highlight else { return }
        lastWindowNumber = window?.windowNumber
        lastRect = rect
        lastEnabled = enabled
        lastHighlight = highlight
        let controller = FirstUseTourController.controller(for: kind)
        // A retired SwiftUI branch can leave the window after its replacement
        // has attached. Never let its final, windowless layout reclaim the key.
        if window == nil { controller.detach(self) }
        else { controller.attach(self) }
    }
}

@MainActor
final class FirstUseTourController {
    private static var controllers: [FirstUseTourKind: FirstUseTourController] = [:]
    // Focus notifications may resume a temporarily suspended tour. A complete
    // permission-page visit needs a stronger gate, including its opening film
    // and System Settings round trip, even for an already-authorized install.
    private static var permissionPageIsPresented = false
    private static var permissionIntroIsActive = false
    private static var appDialogIsPresented = false
    static func setAppDialogPresented(_ presented: Bool) {
        appDialogIsPresented = presented
        for controller in controllers.values {
            if presented { controller.suspend() }
            else { controller.resume() }
        }
    }
    static func setPermissionIntroActive(_ active: Bool) {
        guard permissionIntroIsActive != active else { return }
        permissionIntroIsActive = active
        if active {
            controllers[.permissions]?.suspend()
        }
    }
    static func setPermissionPagePresented(_ presented: Bool) {
        guard permissionPageIsPresented != presented else { return }
        permissionPageIsPresented = presented
        for kind in [FirstUseTourKind.recorder, .editor] {
            guard let controller = controllers[kind] else { continue }
            if presented { controller.suspend() }
            else { controller.resume() }
        }
    }
    /// The workspace monitors and this guide can be installed in either
    /// order. Reserve only navigation keys while the callout is on screen.
    static func ownsNavigation(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        return controllers.values.contains { $0.canNavigate(event) }
    }

    private func canNavigate(_ event: NSEvent) -> Bool {
        guard [36, 76, 123, 124, 53].contains(event.keyCode), !completed,
              !isSuspended, !isDismissing, !isBlockedByModalSurface,
              let owner, let cardPanel, cardPanel.isVisible,
              let window = event.window, window === owner || window === cardPanel,
              owner.attachedSheet == nil, NSApp.modalWindow == nil, !event.targetsPresentedContent,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              !(window.firstResponder is NSText), !(window.firstResponder is NSTextField) else { return false }
        return true
    }

    static func controller(for kind: FirstUseTourKind) -> FirstUseTourController {
        if let controller = controllers[kind] { return controller }
        let controller = FirstUseTourController(kind: kind)
        controllers[kind] = controller
        return controller
    }

    private final class WeakAnchor {
        weak var view: FirstUseTourAnchorView?
        init(_ view: FirstUseTourAnchorView) { self.view = view }
    }
    let kind: FirstUseTourKind
    private weak var host: FirstUseTourAnchorView?
    private weak var owner: NSWindow?
    private var targets: [String: WeakAnchor] = [:]
    private var index = 0
    private var completed: Bool
    private var updatePending = false
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var shadeView: FirstUseTourShadeView?
    private var cardPanel: FirstUseTourPanel?
    private var startTask: Task<Void, Never>?
    private var popoverObservation: AnyCancellable?
    private var recorderPopoverIsOpen = false
    private var isSuspended = false
    private var isDismissing = false
    private var permissionFlow: PermissionTourFlow?
    private var permissionOpenSettings: ((PermissionTourFlow.Step) -> Void)?
    private var permissionContinue: (() -> Void)?
    private var permissionRefresh: (() async -> PermissionTourFlow.Access)?
    private var permissionReturnTask: Task<Void, Never>?
    private var lastTarget = CGRect.null
    private var lastCardIndex = -1
    private var needsEntrance = false
    private var isHandedOffFromIntro = false
    /// The guide has not been finished or skipped, so it will present itself
    /// as soon as its page allows.
    var isPending: Bool { !completed }
    private var preferenceKey: String { "onboarding.tour.\(kind.rawValue).completed" }
    private var isBlockedByModalSurface: Bool {
        Self.appDialogIsPresented || recorderPopoverIsOpen
            || (kind != .permissions && Self.permissionPageIsPresented)
            || (kind == .permissions && Self.permissionIntroIsActive)
    }

    private init(kind: FirstUseTourKind) {
        self.kind = kind
        completed = UserDefaults.standard.bool(forKey: "onboarding.tour.\(kind.rawValue).completed")
        if kind == .recorder {
            // A nonactivating recorder can open a menu without any key-window
            // change. Keep the current step and let the menu own the space.
            popoverObservation = RecorderPopoverPresenter.shared.$identifier.sink { [weak self] id in
                let isOpen = id != nil
                guard let self, self.recorderPopoverIsOpen != isOpen else { return }
                self.recorderPopoverIsOpen = isOpen
                if isOpen { self.dismissGuide() }
                else { self.requestUpdate() }
            }
        }
    }

    func configurePermissions(access: PermissionTourFlow.Access, isReview: Bool,
                              openSettings: @escaping (PermissionTourFlow.Step) -> Void,
                              onContinue: @escaping () -> Void,
                              refresh: @escaping () async -> PermissionTourFlow.Access) {
        guard kind == .permissions else { return }
        permissionReturnTask?.cancel()
        permissionReturnTask = nil
        permissionFlow = PermissionTourFlow(access: access, isReview: isReview)
        permissionOpenSettings = openSettings
        permissionContinue = onContinue
        permissionRefresh = refresh
        index = permissionFlow?.step.rawValue ?? 0
        lastCardIndex = -1
        requestUpdate()
    }

    func updatePermissions(_ access: PermissionTourFlow.Access) {
        guard var flow = permissionFlow, flow.access != access else { return }
        flow.update(access)
        permissionFlow = flow
        if index == flow.step.rawValue { lastCardIndex = -1 }
        index = flow.step.rawValue
        requestUpdate()
    }

    func beginPermissionSettings(_ step: PermissionTourFlow.Step) {
        permissionFlow?.openedSettings(for: step)
        index = permissionFlow?.step.rawValue ?? index
        suspend()
    }

    func completePermissions() {
        guard kind == .permissions else { return }
        finish()
    }

    private func refreshPermissionsOnReturn() {
        guard permissionReturnTask == nil, let refresh = permissionRefresh,
              NSApp.isActive, owner?.isVisible == true, host?.enabled == true,
              NSApp.keyWindow === owner || NSApp.keyWindow === cardPanel else { return }
        permissionReturnTask = Task { @MainActor [weak self] in
            let access = await refresh()
            guard let self, !Task.isCancelled else { return }
            self.permissionReturnTask = nil
            guard NSApp.isActive, self.owner?.isVisible == true,
                  NSApp.keyWindow === self.owner || NSApp.keyWindow === self.cardPanel else { return }
            self.permissionFlow?.returnedFromSettings(access: access)
            self.index = self.permissionFlow?.step.rawValue ?? self.index
            self.lastCardIndex = -1
            self.isSuspended = false
            self.requestUpdate()
        }
    }

    func prepareReplay() {
        completed = false
        index = 0
        suspend()
    }


    /// Called before opening System Settings or a modal App surface. Never keep
    /// a tutorial panel above an OS permission/password dialog.
    func suspend() { isSuspended = true; dismissGuide() }
    func resume() {
        guard !isDismissing, !completed, !isBlockedByModalSurface else { return }
        if kind == .permissions, permissionFlow?.settingsStep != nil {
            refreshPermissionsOnReturn()
            return
        }
        isSuspended = false
        requestUpdate()
    }
    func resumeImmediately(handedOffFromIntro: Bool = false) {
        guard !isDismissing, !completed, !isBlockedByModalSurface else { return }
        if kind == .permissions, permissionFlow?.settingsStep != nil {
            refreshPermissionsOnReturn()
            return
        }
        isSuspended = false
        updatePending = false
        isHandedOffFromIntro = handedOffFromIntro
        update()
    }

    fileprivate func attach(_ view: FirstUseTourAnchorView) {
        if let target = view.target {
            if targets[target]?.view !== view { targets[target] = WeakAnchor(view) }
        } else {
            if owner !== view.window {
                if owner != nil { dismissGuide() }
                observe(view.window)
            }
            host = view
        }
        guard !completed else { return }
        requestUpdate()
    }

    fileprivate func detach(_ view: FirstUseTourAnchorView) {
        if host === view {
            host = nil
            observe(nil)
            dismissGuide()
        }
        if let target = view.target, targets[target]?.view === view {
            targets.removeValue(forKey: target)
            requestUpdate()
        }
    }

    private func observe(_ window: NSWindow?) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        owner = window
        guard let window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didDeminiaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestUpdate() }
            })
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissGuide() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume() }
        })
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didChangeScreenParametersNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            })
        }
        for name in [NSApplication.didResignActiveNotification, NSApplication.didHideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismissGuide() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let next = NSApp.keyWindow,
                      next !== self.owner, next !== self.cardPanel else { return }
                if self.recorderPopoverIsOpen, next.parent === self.owner { return }
                self.suspend()
            }
        })
    }

    func requestUpdate() {
        guard !completed, !isSuspended, !isBlockedByModalSurface, !updatePending else { return }
        updatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updatePending = false
            self.update()
        }
    }

    private func update() {
        // A layout update queued before opening Settings must not cancel the
        // fresh permission check that is resuming this suspended tour.
        guard !isSuspended, !isBlockedByModalSurface else { return }
        guard !completed, let host, host.enabled, let owner, owner.isVisible,
              !owner.isMiniaturized, NSApp.isActive, !NSApp.isHidden,
              let screen = owner.screen else { dismissGuide(); return }
        guard NSApp.keyWindow == nil || NSApp.keyWindow === owner || NSApp.keyWindow === cardPanel else {
            dismissGuide(); return
        }
        var step = kind.steps[index]
        if let flow = permissionFlow, flow.step != .ready, flow.access.grants(flow.step) {
            step = FirstUseTourStep(step.target, step.title,
                flow.step == .screen ? "屏幕录制已授权，无需重复设置。可以继续查看下一步。"
                    : "辅助功能已授权，无需重复设置。可以继续查看下一步。", step.symbol, side: step.side)
        }
        // An inspector can be folded by hand mid-tour, including when the
        // window becomes narrow. Never strand the user on a stale card.
        let fallback = step.target == "editor.inspector" ? targets["editor.inspector.button"]?.view : nil
        let primary = targets[step.target]?.view
        guard let anchor = [primary, fallback].compactMap({ $0 }).first(where: {
            $0.window === owner && !$0.bounds.isEmpty && !$0.isHiddenOrHasHiddenAncestor
        }) else {
            // A missing control must not leave a spotlight over a previous
            // layout. Attaching the next live anchor requests a fresh update.
            if cardPanel != nil { dismissGuide() }
            return
        }
        let target = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visibleArea = owner.frame.intersection(screen.visibleFrame)
        let desktop = kind == .editor && visibleArea.width > 386 && visibleArea.height > 370
            ? visibleArea : screen.visibleFrame
        let visible = desktop.insetBy(dx: 12, dy: 12)
        if cardPanel == nil {
            if kind == .permissions {
                // The permission window has already settled into place during the introduction handoff.
                // Install the spotlight immediately to avoid a gap in the handoff.
                installGuide()
            } else {
                guard startTask == nil else { return }
                startTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    guard let self else { return }
                    self.startTask = nil
                    guard !self.isSuspended, !self.isBlockedByModalSurface,
                          self.host?.enabled == true, self.owner?.isVisible == true, NSApp.isActive,
                          NSApp.keyWindow == nil || NSApp.keyWindow === self.owner else { return }
                    self.installGuide()
                    self.requestUpdate()
                }
                return
            }
        }
        guard let shadeView, let cardPanel else { return }
        let cardWidth = min(kind == .editor ? 316 : 302, visible.width)
        let changedStep = lastCardIndex >= 0 && index != lastCardIndex
        if index != lastCardIndex {
            let content = FirstUseTourCard(kind: kind, step: step, index: index, count: kind.steps.count,
                                          onPrevious: { [weak self] in self?.move(-1) },
                                          onNext: { [weak self] in self?.move(1) },
                                          onSkip: { [weak self] in self?.finish() },
                                          primaryTitle: permissionPrimaryTitle,
                                          showsPrevious: permissionFlow?.isReview ?? true)
            cardPanel.contentView = NSHostingView(rootView: content.frame(width: cardWidth).appControlFocusAppearance())
            lastCardIndex = index
        }
        let height = ceil(max(138, cardPanel.contentView?.fittingSize.height ?? 160))
        var obstacle: CGRect?
        if kind == .recorder {
            let tag = owner.childWindows?.first { $0.identifier == RecorderEditorShortcut.identifier && $0.isVisible }
            obstacle = owner.frame.union(tag?.frame ?? .null)
        }
        let cardFrame = Self.cardFrame(target: target, size: CGSize(width: cardWidth, height: height),
                                       visible: visible, side: step.side, avoiding: obstacle)
        if shadeView.superview !== host {
            shadeView.removeFromSuperview()
            host.addSubview(shadeView)
        }
        if shadeView.frame != host.bounds { shadeView.frame = host.bounds }
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        shadeView.show(target: shadeView.convert(anchor.bounds, from: anchor),
                       highlight: anchor.highlight, glides: changedStep && !reducesMotion)
        // Keep the real target aligned during window movement. Only a step
        // change gives the compact callout a short opacity transition.
        let didResize = cardPanel.frame.size != cardFrame.size
        if cardFrame != cardPanel.frame { cardPanel.setFrame(cardFrame, display: false) }
        cardPanel.contentView?.layoutSubtreeIfNeeded()
        cardPanel.displayIfNeeded()
        if didResize { cardPanel.invalidateShadow() }
        if changedStep, !reducesMotion {
            // The callout lets the spotlight lead, then settles beside it.
            cardPanel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.145
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                cardPanel.animator().alphaValue = 1
            }
        }
        cardPanel.orderFront(nil)
        if isHandedOffFromIntro {
            isHandedOffFromIntro = false
            needsEntrance = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                cardPanel.alphaValue = 1
            } else {
                cardPanel.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.25
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    cardPanel.animator().alphaValue = 1
                }
            }
        } else if needsEntrance {
            needsEntrance = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                shadeView.alphaValue = 1
                cardPanel.alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.3
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    shadeView.animator().alphaValue = 1
                    cardPanel.animator().alphaValue = 1
                }
            }
        }
        if lastTarget != target {
            cardPanel.invalidateShadow()
            lastTarget = target
        }
    }

    private func installGuide() {
        guard let owner, let host else { return }
        let shade = FirstUseTourShadeView(frame: host.bounds, kind: kind)
        shade.autoresizingMask = [.width, .height]
        shade.alphaValue = isHandedOffFromIntro ? 1 : 0
        host.addSubview(shade)
        shadeView = shade
        let card = FirstUseTourPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        card.hasShadow = true
        card.sharingType = .readOnly
        card.isOpaque = false
        card.backgroundColor = .clear
        card.isReleasedWhenClosed = false
        card.hidesOnDeactivate = true
        card.level = NSWindow.Level(rawValue: owner.level.rawValue + 3)
        card.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        card.animationBehavior = .none
        card.alphaValue = 0
        owner.addChildWindow(card, ordered: .above)
        needsEntrance = !isHandedOffFromIntro
        cardPanel = card
        card.onSkip = { [weak self] in self?.finish() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.canNavigate(event) else { return event }
            if event.isARepeat { return nil }
            switch event.keyCode {
            case 53: self.finish()
            case 123: self.move(-1)
            default: self.move(1)
            }
            return nil
        }
    }

    private var permissionPrimaryTitle: String? {
        guard let flow = permissionFlow else { return nil }
        switch flow.primaryAction {
        case .openSettings: return appLocalized("打开设置")
        case .advance: return appLocalized("下一步")
        case .enter: return flow.isReview ? appLocalized("完成") : appLocalized("进入 DogSC")
        }
    }

    private func move(_ direction: Int) {
        if var flow = permissionFlow {
            if direction < 0 {
                flow.previous()
            } else {
                switch flow.primaryAction {
                case let .openSettings(step):
                    permissionOpenSettings?(step)
                    return
                case .advance:
                    flow.advance()
                case .enter:
                    permissionContinue?()
                    return
                }
            }
            permissionFlow = flow
            index = flow.step.rawValue
            requestUpdate()
            return
        }
        let next = index + direction
        if next >= kind.steps.count { finish(); return }
        index = max(0, next)
        requestUpdate()
    }

    private func finish() {
        completed = true
        isSuspended = false
        if kind == .editor { ExportPreferencesIntroduction.markSeen() }
        UserDefaults.standard.set(true, forKey: preferenceKey)
        let restoresKey = cardPanel?.isKeyWindow == true
        dismissGuide()
        if restoresKey, NSApp.isActive, owner?.isVisible == true { owner?.makeKeyAndOrderFront(nil) }
    }

    private func dismissGuide() {
        guard !isDismissing else { return }
        isDismissing = true
        defer { isDismissing = false }
        startTask?.cancel(); startTask = nil
        permissionReturnTask?.cancel(); permissionReturnTask = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        shadeView?.removeFromSuperview()
        shadeView = nil
        if let cardPanel {
            cardPanel.parent?.removeChildWindow(cardPanel)
            cardPanel.orderOut(nil)
            cardPanel.contentView = nil
            cardPanel.close()
        }
        cardPanel = nil
        lastCardIndex = -1; lastTarget = .null
        isHandedOffFromIntro = false
    }

    /// Aim the card at the live control, but keep it clear of the whole bar
    /// and any framing button. Try the other sides before sacrificing the gap.
    static func cardFrame(target: CGRect, size: CGSize, visible: CGRect, side: FirstUseTourStep.Side,
                          avoiding obstacle: CGRect? = nil) -> CGRect {
        let anchor = obstacle ?? target
        let gap: CGFloat = 13
        let x = target.midX - size.width / 2
        let y = target.midY - size.height / 2
        let below = CGPoint(x: x, y: anchor.minY - gap - size.height)
        let above = CGPoint(x: x, y: anchor.maxY + gap)
        let left = CGPoint(x: anchor.minX - gap - size.width, y: y)
        let right = CGPoint(x: anchor.maxX + gap, y: y)
        let candidates: [CGPoint] = switch side {
        case .below: [below, above, left, right]
        case .above: [above, below, left, right]
        case .left: [left, right, above, below]
        case .right: [right, left, above, below]
        }
        // Allow for rounding the card's origin to whole points.
        let minimumGap = gap - 1
        let clearance = anchor.insetBy(dx: -minimumGap, dy: -minimumGap)
        var fallback: CGRect?
        for point in candidates {
            let origin = CGPoint(x: min(max(point.x.rounded(), visible.minX), visible.maxX - size.width),
                                 y: min(max(point.y.rounded(), visible.minY), visible.maxY - size.height))
            let result = CGRect(origin: origin, size: size)
            if !result.intersects(clearance) { return result }
            if fallback == nil && !result.intersects(anchor) { fallback = result }
        }
        return fallback ?? CGRect(x: (visible.midX - size.width / 2).rounded(), y: visible.minY,
                                  width: size.width, height: size.height)
    }
}

private final class FirstUseTourPanel: NSPanel {
    var onSkip: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onSkip?() }
}

/// The dimmer never receives input, even inside its opaque region. The live
/// permission button remains clickable; there is no synthetic forwarded click.
/// The recorder only moves a focus ring, leaving the bar's fill and alpha
/// untouched. Larger windows also dim the area outside that ring.
final class FirstUseTourShadeView: NSView {
    private let shade: CAShapeLayer?
    private let edge = CAShapeLayer()
    private let kind: FirstUseTourKind

    init(frame frameRect: NSRect, kind: FirstUseTourKind) {
        self.kind = kind
        shade = kind == .recorder ? nil : CAShapeLayer()
        super.init(frame: frameRect)
        wantsLayer = true
        if let shade {
            shade.fillRule = .evenOdd
            shade.fillColor = NSColor(white: 0.025, alpha: 0.19).cgColor
            layer?.addSublayer(shade)
        }
        edge.fillColor = nil
        edge.lineWidth = kind == .recorder ? 1.6 : 1.35
        layer?.addSublayer(edge)
        layoutLayers()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layoutLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutLayers()
    }

    private func layoutLayers() {
        let scale = window?.backingScaleFactor ?? 1
        guard edge.frame != bounds || edge.contentsScale != scale else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade?.contentsScale = scale
        shade?.frame = bounds
        edge.contentsScale = scale
        edge.frame = bounds
        CATransaction.commit()
    }

    func show(target: CGRect, highlight: FirstUseTourHighlight, glides: Bool) {
        guard !bounds.isEmpty else { return }
        let frame: CGRect
        switch kind {
        case .recorder:
            let expanded = target.insetBy(dx: -4, dy: -3)
            let available = expanded.intersection(bounds.insetBy(dx: 3, dy: 3))
            frame = available.insetBy(dx: edge.lineWidth / 2, dy: edge.lineWidth / 2)
        case .editor:
            frame = target.intersection(bounds.insetBy(dx: 5, dy: 5))
        case .permissions:
            frame = target.intersection(bounds.insetBy(dx: 2, dy: 2))
        }
        guard !frame.isNull, frame.width > 3, frame.height > 3 else { return }
        let outline = highlight.path(in: frame)
        layoutLayers()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let shade {
            let cover = CGMutablePath()
            cover.addRect(bounds)
            cover.addPath(outline)
            setPath(cover, on: shade, glides: glides)
        }
        edge.strokeColor = SkyInk.action.withAlphaComponent(kind == .recorder ? 0.84 : 1).cgColor
        setPath(outline, on: edge, glides: glides)
        CATransaction.commit()
    }

    private func setPath(_ path: CGPath, on layer: CAShapeLayer, glides: Bool) {
        guard layer.path != path else { return }
        if glides, let previous = layer.path {
            let glide: CABasicAnimation
            if kind == .recorder {
                let motion = RecorderMotion.settleSpring
                let spring = CASpringAnimation(keyPath: "path")
                spring.mass = motion.mass
                spring.stiffness = motion.stiffness
                spring.damping = motion.damping
                spring.duration = motion.settlingDuration
                glide = spring
            } else {
                glide = CABasicAnimation(keyPath: "path")
                glide.duration = 0.36
                glide.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.1, 1)
            }
            glide.fromValue = layer.presentation()?.path ?? previous
            glide.toValue = path
            layer.add(glide, forKey: "glide")
        } else {
            // A resize or layout change can interrupt an in-flight step.
            layer.removeAnimation(forKey: "glide")
        }
        layer.path = path
    }
}

struct FirstUseTourCard: View {
    let kind: FirstUseTourKind
    let step: FirstUseTourStep
    let index: Int
    let count: Int
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onSkip: () -> Void
    var primaryTitle: String? = nil
    var showsPrevious = true

    private var lesson: EditorLesson.Example? {
        switch step.target {
        case "editor.library": .library
        case "editor.canvasbar": .monitor
        case "editor.inspector": .inspector
        case "editor.timeline": .timeline
        case "editor.cuts": .trim
        case ExportPreferencesIntroduction.target: .deliver
        case "editor.export": .deliver
        default: nil
        }
    }

    var body: some View {
        let shell = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(appLocalized(step.title))
                    .font(.appUI(size: 15, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                Spacer(minLength: 0)
                Button(action: onSkip) {
                    AppLineIcon(kind: .close, size: 12).frame(width: 23, height: 23)
                }
                .buttonStyle(FirstUseTourButtonStyle())
                .accessibilityLabel(appLocalized("跳过引导")).help(appLocalized("跳过引导"))
            }
            if let lesson {
                EditorLesson(step: lesson, title: step.title)
                    .frame(height: 68)
            }
            Text(appLocalized(step.detail))
                .font(.appUI(size: 12.5, weight: .medium)).foregroundStyle(EditorTheme.bodyText)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                // Reserve three lines so advancing a recorder step keeps the
                // buttons in place. Longer localized text can still expand.
                .frame(minHeight: kind == .recorder ? 51 : nil, alignment: .topLeading)
            HStack(spacing: 6) {
                Text("\(index + 1) / \(count)")
                    .font(.appUI(size: 11.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(EditorTheme.secondaryText)
                    .accessibilityLabel(String(format: appLocalized("第 %d 步，共 %d 步"), index + 1, count))
                Spacer(minLength: 0)
                if showsPrevious, index > 0 {
                    Button(action: onPrevious) {
                        AppLineIcon(kind: .chevronLeft, size: 12).frame(width: 30, height: 28)
                    }
                    .buttonStyle(FirstUseTourButtonStyle()).accessibilityLabel(appLocalized("上一步"))
                }
                Button(action: onNext) {
                    Text(primaryTitle ?? appLocalized(index == count - 1 ? "完成" : "下一步"))
                        .font(.appUI(size: 12.5, weight: .semibold)).padding(.horizontal, 12).frame(height: 28)
                }
                .buttonStyle(FirstUseTourButtonStyle(primary: true))
            }
            .padding(.top, 3)
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .background(EditorTheme.panelRaised, in: shell)
        .clipShape(shell)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("首次使用引导"))
    }
}

private struct FirstUseTourButtonStyle: ButtonStyle {
    var primary = false
    @State private var hovered = false
    @FocusState private var focused: Bool
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return configuration.label
            .foregroundStyle(primary ? EditorTheme.onAccentFill : EditorTheme.secondaryText)
            .background(primary ? EditorTheme.accent : EditorTheme.chrome(configuration.isPressed ? 0.1 : hovered ? 0.06 : 0), in: shape)
            .overlay(shape.fill(Color.black.opacity(primary ? (configuration.isPressed ? 0.14 : hovered ? 0.07 : 0) : 0)))
            .overlay(shape.strokeBorder(EditorTheme.accent.opacity(focused ? 1 : 0), lineWidth: 2))
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(SpringMotion.contact, value: hovered)
            .focused($focused).focusEffectDisabled()
    }
}
