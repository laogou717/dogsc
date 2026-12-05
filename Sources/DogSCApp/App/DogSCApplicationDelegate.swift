import AppKit
import OSLog
import QuartzCore
import RecorderCore
import SwiftUI

@MainActor
final class DogSCApplicationDelegate: NSObject,
    NSApplicationDelegate,
    NSMenuDelegate,
    NSMenuItemValidation {
    private var model: AppModel?
    /// Finder may deliver an `open urls` event before
    /// `applicationDidFinishLaunching`. Dropping it leaves the recorder bar
    /// open even though the user explicitly double-clicked a project.
    private var pendingProjectURL: URL?
    private var didFinishLaunching = false
    private let settingsWindowController = AppSettingsWindowController.shared
    private var settingsShortcutMonitor: Any?
    private var recordingMarkerHotKey: RecordingMarkerHotKey?
    private var keyWindowObservation: NSObjectProtocol?
    private var languageBinding: AppLanguageBinding?
    private var isWaitingForRecordingCompletionDecision = false

    /// Pure launch-order policy kept separate from AppKit callbacks so a cold
    /// open always consumes the pending project exactly once.
    static func projectURLToOpen(
        modelIsReady: Bool,
        pendingURL: URL?,
        incomingURL: URL?
    ) -> (pending: URL?, immediate: URL?) {
        guard modelIsReady else {
            return (incomingURL ?? pendingURL, nil)
        }
        // Readiness consumes the queued request exactly once. A newly delivered
        // URL wins; otherwise the launch-time pending URL is drained.
        return (nil, incomingURL ?? pendingURL)
    }
    private var statusItem: NSStatusItem?
    private var cachedRecentSummaries: [RecentProjectSummary] = []
    private var isRefreshingRecentSummaries = false
    private let projectMediaMenuIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.project-media-menu"
    )
    private let projectMediaSeparatorIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.project-media-separator"
    )
    private let exportProjectMediaItemIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.export-project-media"
    )
    private let replaceCameraMediaItemIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.replace-camera-media"
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppFilePanel.monitorDevelopmentBuild()
        AppPreferences.applyAppearancePreferenceToOpenWindows()
        NSApplication.shared.setActivationPolicy(.regular)
        // APP-001 / UX-024 / APP-004: 应用图标为单一品牌资产（Info.plist
        // CFBundleIconFile -> AppIcon.icns），Dock、切换器与编辑器工具栏
        // 统一使用打包图标，不再在运行时更换。
        let model = AppModel()
        self.model = model
        recordingMarkerHotKey = RecordingMarkerHotKey(model: model)
        WindowCoordinator.install(model: model)
        // Keep the MCP launcher and installed skills pointing at this copy.
        AgentIntegrations.shared.refreshStableFiles()
        ProjectStore.synchronizeSystemRecentProjects()
        didFinishLaunching = true
        let launchOpen = Self.projectURLToOpen(
            modelIsReady: true,
            pendingURL: pendingProjectURL,
            incomingURL: nil
        )
        pendingProjectURL = launchOpen.pending
        if let url = launchOpen.immediate {
            model.requestOpenProject(at: url)
        }
        installStatusItem()
        installSettingsShortcutMonitor()
        installKeyWindowMenuRefresh()
        languageBinding = AppLanguageBinding { [weak self] in
            guard let self else { return }
            self.refreshMainMenuBindings()
            if let menu = self.statusItem?.menu { self.rebuildStatusMenu(menu) }
            self.statusItem?.button?.setAccessibilityLabel(
                String(format: appLocalized("%@菜单"), AppIdentity.displayName)
            )
        }
        AppUpdateController.shared.startIfEligible()
        DispatchQueue.main.async { [weak self] in
            self?.refreshMainMenuBindings()
            AppFilePanel.prepareOpenPanel()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        WindowCoordinator.prepareExternalProjectPresentation()
        let resolution = Self.projectURLToOpen(
            modelIsReady: didFinishLaunching && model != nil,
            pendingURL: pendingProjectURL,
            incomingURL: url
        )
        pendingProjectURL = resolution.pending
        if let immediate = resolution.immediate, let model {
            model.requestOpenProject(at: immediate)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        AppLanguageSettings.shared.refreshFromPreferences()
        model?.resumeRequiredPermissionOnboardingAfterActivation()
        refreshMainMenuBindings()
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        // WindowCoordinator creates the recorder or permission surface. There
        // is no untitled document; the remaining SwiftUI scene is settings.
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        WindowCoordinator.bringCurrentWindowFront()
        // Reopening has already been handled by the current app phase. Do not
        // let the framework additionally open its default settings scene.
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model,
              model.phase == .recordingComplete || model.phase == .recording
                || (model.phase == .finishing && model.recordingRuns.active != nil)
                || AgentChatModel.shared.needsTerminationWait
                || WindowCoordinator.hasRecordingProjectEditor
        else { return .terminateNow }
        guard !isWaitingForRecordingCompletionDecision,
              !model.isResolvingCompletedRecording,
              !AppDialogPresenter.isPresenting else { return .terminateCancel }
        isWaitingForRecordingCompletionDecision = true
        let owner = sender.keyWindow
        Task { @MainActor [weak self] in
            if model.phase == .recording { model.stopRecording() }
            guard await AgentChatModel.shared.prepareForTermination() else {
                self?.isWaitingForRecordingCompletionDecision = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            if let finishing = model.finishingTask { await finishing.value }
            guard model.phase != .recording,
                  !(model.phase == .finishing && model.recordingRuns.active != nil) else {
                self?.isWaitingForRecordingCompletionDecision = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            var shouldTerminate = await WindowCoordinator.flushRecordingProjectEditorForTermination()
            if shouldTerminate, model.phase == .recordingComplete {
                let decisionOwner = owner?.isVisible == true ? owner : sender.keyWindow
                shouldTerminate = await model.confirmCompletedRecordingForTermination(relativeTo: decisionOwner)
            }
            self?.isWaitingForRecordingCompletionDecision = false
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AgentChatModel.shared.closeIdleSessionsForTermination()
        recordingMarkerHotKey?.invalidate()
        recordingMarkerHotKey = nil
        if let settingsShortcutMonitor {
            NSEvent.removeMonitor(settingsShortcutMonitor)
            self.settingsShortcutMonitor = nil
        }
        if let keyWindowObservation {
            NotificationCenter.default.removeObserver(keyWindowObservation)
            self.keyWindowObservation = nil
        }
        // Tear down UI first so editor display links/players receive
        // onDisappear, then synchronously release idle capture device graphs.
        WindowCoordinator.shutdown()
        model?.shutdownForApplicationTermination()
        model = nil
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    /// macOS already places NSDocumentController's recent files above this
    /// custom section and current windows below it. Keep this menu limited to
    /// app actions; repeating the project list here produced two competing
    /// recent-project sections in the same Dock menu.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: AppIdentity.displayName)
        menu.addItem(dockActionItem(
            title: String(
                format: appLocalized("显示%@"),
                AppIdentity.displayName
            ),
            symbol: "macwindow",
            action: #selector(showCurrentWindowFromStatusItem(_:))
        ))
        menu.addItem(dockActionItem(
            title: appLocalized("打开项目…"),
            symbol: "folder",
            action: #selector(openProjectFromDock(_:))
        ))
        menu.addItem(.separator())
        menu.addItem(dockActionItem(
            title: appLocalized("设置…"),
            symbol: "gearshape",
            action: #selector(openSettingsFromStatusItem(_:))
        ))
        return menu
    }

    private func dockActionItem(
        title: String,
        symbol: String,
        action: Selector
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = EditorSymbolImage.image(symbol, size: 15, description: title)
        return item
    }

    @objc private func openProjectFromDock(_ sender: NSMenuItem) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        model?.openProjectPicker()
    }

    @objc private func openRecentProject(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        // URL routing keeps a live take separate and safely saves editor switches.
        WindowCoordinator.prepareExternalProjectPresentation()
        model?.requestOpenProject(at: URL(fileURLWithPath: path, isDirectory: true))
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let applicationName = AppIdentity.displayName
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // A full-colour Dock icon becomes a pale square at 18pt and is
            // illegible in the monochrome macOS status bar. Use the native
            // recording symbol here; the branded asset remains authoritative
            // for Dock, app switcher and the editor toolbar.
            let statusImage = NSImage(
                systemSymbolName: "record.circle",
                accessibilityDescription: applicationName
            ) ?? NSImage()
            statusImage.isTemplate = true
            button.image = statusImage
            button.imageScaling = .scaleProportionallyDown
            button.imagePosition = .imageOnly
            button.toolTip = applicationName
            button.setAccessibilityLabel(
                String(format: appLocalized("%@菜单"), applicationName)
            )
        }

        let menu = NSMenu(title: applicationName)
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildStatusMenu(menu)
        refreshRecentSummariesInBackground()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        rebuildStatusMenu(menu)
        refreshRecentSummariesInBackground()
    }

    private func refreshRecentSummariesInBackground() {
        guard !isRefreshingRecentSummaries else { return }
        isRefreshingRecentSummaries = true
        Task.detached(priority: .utility) { [weak self] in
            let summaries = ProjectStore.recentProjectSummaries(limit: 8)
            await MainActor.run {
                guard let self else { return }
                self.isRefreshingRecentSummaries = false
                if summaries != self.cachedRecentSummaries {
                    self.cachedRecentSummaries = summaries
                    if let targetMenu = self.statusItem?.menu {
                        self.populateRecentProjectsSubmenu(in: targetMenu)
                    }
                }
            }
        }
    }

    private func populateRecentProjectsSubmenu(in menu: NSMenu) {
        guard let recentMenu = menu.items.first(where: { $0.submenu?.title == appLocalized("最近项目") })?.submenu else {
            return
        }
        recentMenu.removeAllItems()
        let summaries = cachedRecentSummaries
        if summaries.isEmpty {
            recentMenu.addItem(
                NSMenuItem(
                    title: appLocalized("暂无最近项目"),
                    action: nil,
                    keyEquivalent: ""
                )
            )
        } else {
            for summary in summaries {
                let recentItem = NSMenuItem(
                    title: summary.menuTitle,
                    action: #selector(openRecentProject(_:)),
                    keyEquivalent: ""
                )
                recentItem.target = self
                recentItem.representedObject = summary.url.path
                recentItem.toolTip = summary.url.path
                recentMenu.addItem(recentItem)
            }
        }
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let applicationName = AppIdentity.displayName

        let showApp = NSMenuItem(
            title: String(format: appLocalized("显示%@"), applicationName),
            action: #selector(showCurrentWindowFromStatusItem(_:)),
            keyEquivalent: ""
        )
        showApp.target = self
        menu.addItem(showApp)

        let recentRoot = NSMenuItem(
            title: appLocalized("最近项目"),
            action: nil,
            keyEquivalent: ""
        )
        let recentMenu = NSMenu(title: appLocalized("最近项目"))
        recentRoot.submenu = recentMenu
        menu.addItem(recentRoot)
        populateRecentProjectsSubmenu(in: menu)
        menu.addItem(.separator())

        let sound = NSMenuItem(
            title: appLocalized("导出完成提示音"),
            action: #selector(toggleExportCompletionSound(_:)),
            keyEquivalent: ""
        )
        sound.target = self
        sound.state = AppPreferences.isExportCompletionSoundEnabled ? .on : .off
        menu.addItem(sound)

        menu.addItem(.separator())

        let systemAudio = NSMenuItem(
            title: appLocalized("下次录制系统声音"),
            action: #selector(toggleDefaultSystemAudio(_:)),
            keyEquivalent: ""
        )
        systemAudio.target = self
        systemAudio.state = AppPreferences.isDefaultSystemAudioRecordingEnabled
            ? .on : .off
        systemAudio.isEnabled = canChangeRecordingAudioDefaults
        menu.addItem(systemAudio)

        let microphoneName = UserDefaults.standard.string(
            forKey: CaptureDevicePreferenceKey.microphoneName
        )
        let microphone = NSMenuItem(
            title: microphoneName.map {
                String(format: appLocalized("下次录制麦克风（%@）"), $0)
            } ?? appLocalized("下次录制麦克风"),
            action: #selector(toggleDefaultMicrophone(_:)),
            keyEquivalent: ""
        )
        microphone.target = self
        microphone.state = AppPreferences.isDefaultMicrophoneRecordingEnabled
            ? .on : .off
        microphone.isEnabled = canChangeRecordingAudioDefaults
        menu.addItem(microphone)
        menu.addItem(.separator())

        let settings = NSMenuItem(
            title: appLocalized("设置…"),
            action: #selector(openSettingsFromStatusItem(_:)),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)

        let guide = NSMenuItem(
            title: appLocalized("首次使用引导…"),
            action: #selector(openFirstLaunchGuide(_:)),
            keyEquivalent: ""
        )
        guide.target = self
        guide.isEnabled = FirstLaunchGuideAccess.shared.isAvailable
        menu.addItem(guide)
        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: String(format: appLocalized("退出%@"), applicationName),
            action: #selector(quitFromStatusItem(_:)),
            keyEquivalent: "q"
        )
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func showCurrentWindowFromStatusItem(_ sender: NSMenuItem) {
        WindowCoordinator.bringCurrentWindowFront()
    }

    @objc private func toggleExportCompletionSound(_ sender: NSMenuItem) {
        let enabled = !AppPreferences.isExportCompletionSoundEnabled
        UserDefaults.standard.set(
            enabled,
            forKey: AppPreferences.exportCompletionSoundEnabledKey
        )
        sender.state = enabled ? .on : .off
    }

    private var canChangeRecordingAudioDefaults: Bool {
        guard let phase = model?.phase else { return false }
        return phase == .setup || phase == .editor
    }

    @objc private func toggleDefaultSystemAudio(_ sender: NSMenuItem) {
        guard canChangeRecordingAudioDefaults else { return }
        let enabled = !AppPreferences.isDefaultSystemAudioRecordingEnabled
        model?.setDefaultSystemAudioRecordingEnabled(enabled)
        sender.state = enabled ? .on : .off
    }

    @objc private func toggleDefaultMicrophone(_ sender: NSMenuItem) {
        guard canChangeRecordingAudioDefaults else { return }
        let enabled = !AppPreferences.isDefaultMicrophoneRecordingEnabled
        model?.setDefaultMicrophoneRecordingEnabled(enabled)
        sender.state = enabled ? .on : .off
    }

    @objc private func openSettingsFromStatusItem(_ sender: NSMenuItem) {
        settingsWindowController.show()
    }

    @objc private func openFirstLaunchGuide(_ sender: NSMenuItem) {
        WindowCoordinator.showFirstLaunchGuide()
    }

    private func installSettingsShortcutMonitor() {
        guard settingsShortcutMonitor == nil else { return }
        settingsShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard NSApp.modalWindow == nil else { return event }
            let modifiers = event.modifierFlags.intersection([
                .command, .shift, .option, .control,
            ])
            guard modifiers == [.command],
                  event.charactersIgnoringModifiers == "," else { return event }
            self?.settingsWindowController.show()
            return nil
        }
    }

    @objc private func openAboutFromApplicationMenu(_ sender: NSMenuItem) {
        settingsWindowController.show(section: .about)
    }

    /// SwiftUI contributes the standard application submenu, but this app's
    /// key windows are AppKit-owned. Retarget the two app-level actions so they
    /// remain available from the recorder, editor, and menu-bar extra alike.
    private func installApplicationMenuActions() {
        guard let applicationMenu = NSApplication.shared.mainMenu?.items.first?.submenu
        else { return }

        if let about = applicationMenu.items.first(where: {
            $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:))
                || $0.action == #selector(openAboutFromApplicationMenu(_:))
                || $0.title.hasPrefix("关于")
        }) {
            about.target = self
            about.title = String(format: appLocalized("关于%@"), AppIdentity.displayName)
            about.action = #selector(openAboutFromApplicationMenu(_:))
            about.isEnabled = true
        }

        if let settings = applicationMenu.items.first(where: {
            $0.keyEquivalent == "," || $0.title.hasPrefix("设置")
        }) {
            settings.target = self
            settings.title = appLocalized("设置…")
            settings.action = #selector(openSettingsFromStatusItem(_:))
            settings.keyEquivalent = ","
            settings.keyEquivalentModifierMask = [.command]
            settings.isEnabled = true
        }

        if let quit = applicationMenu.items.first(where: {
            $0.action == #selector(NSApplication.terminate(_:))
                || $0.action == #selector(quitFromStatusItem(_:))
                || $0.title.hasPrefix("退出")
        }) {
            quit.target = self
            quit.title = String(format: appLocalized("退出%@"), AppIdentity.displayName)
            quit.action = #selector(quitFromStatusItem(_:))
            quit.keyEquivalent = "q"
            quit.keyEquivalentModifierMask = [.command]
            quit.isEnabled = true
        }
        applicationMenu.items.first(where: {
            $0.action == #selector(openFirstLaunchGuide(_:))
        })?.title = appLocalized("首次使用引导…")
    }

    /// SwiftUI can replace scene-contributed menu items when a sheet becomes
    /// key or hands focus back to its parent window. Reapply the small AppKit
    /// menu contract after that transition settles so File does not disappear
    /// and the unavailable generated Help menu cannot return.
    private func installKeyWindowMenuRefresh() {
        guard keyWindowObservation == nil else { return }
        keyWindowObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshMainMenuBindings()
            }
        }
    }

    func refreshMainMenuBindings() {
        installApplicationMenuActions()
        EditorMenuBridge.shared.installMainMenuItems()
        installProjectMediaMenu()
        setMainMenuEditorMode(WindowCoordinator.activeEditorModel != nil)
    }

    func setMainMenuEditorMode(_ isEditor: Bool) {
        EditorMenuBridge.shared.setEditorMenuItemsVisible(isEditor)
    }

    @objc private func quitFromStatusItem(_ sender: NSMenuItem) {
        if EditorMenuBridge.shared.isEditorActive {
            EditorMenuBridge.shared.quitRequest.send()
        } else {
            NSApplication.shared.terminate(sender)
        }
    }

    private func installProjectMediaMenu() {
        guard let mainMenu = NSApplication.shared.mainMenu else { return }

        // Remove the former two-item top-level menu if this method is invoked
        // again in a process that installed the legacy layout.
        if let legacyRoot = mainMenu.items.first(where: {
            $0.identifier == projectMediaMenuIdentifier
        }) {
            mainMenu.removeItem(legacyRoot)
        }

        let fileMenuIdentifier = NSUserInterfaceItemIdentifier(
            "cn.laogou.dogsc.file-menu"
        )
        guard let fileMenu = mainMenu.items.first(where: {
            $0.identifier == fileMenuIdentifier
        })?.submenu else { return }
        fileMenu.items.first(where: {
            $0.action == #selector(exportProjectSourceMedia(_:))
        })?.title = appLocalized("导出项目源文件…")
        fileMenu.items.first(where: {
            $0.action == #selector(importCameraReplacement(_:))
        })?.title = appLocalized("替换这份录制的摄像头…")
        guard !fileMenu.items.contains(where: {
            $0.action == #selector(exportProjectSourceMedia(_:))
                || $0.action == #selector(importCameraReplacement(_:))
        }) else { return }

        if !fileMenu.items.isEmpty {
            let separator = NSMenuItem.separator()
            separator.identifier = projectMediaSeparatorIdentifier
            fileMenu.addItem(separator)
        }

        let exportSources = NSMenuItem(
            title: appLocalized("导出项目源文件…"),
            action: #selector(exportProjectSourceMedia(_:)),
            keyEquivalent: ""
        )
        exportSources.target = self
        exportSources.identifier = exportProjectMediaItemIdentifier
        fileMenu.addItem(exportSources)

        let importAligned = NSMenuItem(
            title: appLocalized("替换这份录制的摄像头…"),
            action: #selector(importCameraReplacement(_:)),
            keyEquivalent: ""
        )
        importAligned.target = self
        importAligned.identifier = replaceCameraMediaItemIdentifier
        fileMenu.addItem(importAligned)
    }

    @objc private func exportProjectSourceMedia(_ sender: NSMenuItem) {
        WindowCoordinator.activeEditorModel?.exportCurrentProjectSourceMedia()
    }

    @objc private func importCameraReplacement(_ sender: NSMenuItem) {
        guard let sourceID = EditorMenuBridge.shared.currentRecordingSourceID() else { return }
        WindowCoordinator.activeEditorModel?.importCameraReplacement(sourceID: sourceID)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openFirstLaunchGuide(_:)) {
            return FirstLaunchGuideAccess.shared.isAvailable
        }
        guard menuItem.action == #selector(exportProjectSourceMedia(_:))
                || menuItem.action == #selector(importCameraReplacement(_:))
        else { return true }
        guard let model = WindowCoordinator.activeEditorModel,
              !model.isMediaExchangeRunning else { return false }
        if menuItem.action == #selector(importCameraReplacement(_:)) {
            return EditorMenuBridge.shared.currentRecordingSourceID().flatMap { model.project.source($0)?.media.camera } != nil
                && !model.exporter.isExporting
        }
        return model.recordingURL != nil
    }
}
