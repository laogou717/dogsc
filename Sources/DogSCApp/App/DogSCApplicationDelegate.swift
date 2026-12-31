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
    private var model: AppModel? { WindowCoordinator.recorderModel }
    private var pendingProjectURL: URL?
    private var didFinishLaunching = false
    private let settingsWindowController = AppSettingsWindowController.shared
    private var settingsShortcutMonitor: Any?
    private var mainMenuObservation: NSKeyValueObservation?
    private weak var observedMainMenu: NSMenu?
    private var menuRefreshPending = false
    private var refreshingMenu = false
    private var languageBinding: AppLanguageBinding?
    private var awaitingTerminationDecision = false

    static func projectURLToOpen(
        modelIsReady: Bool,
        pendingURL: URL?,
        incomingURL: URL?
    ) -> (pending: URL?, immediate: URL?) {
        guard modelIsReady else {
            return (incomingURL ?? pendingURL, nil)
        }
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        PreparedVideoDirectory.reclaimInterruptedWork()
        RunningAppBuild.current.startMonitoring()
        AppPreferences.applyAppearancePreferenceToOpenWindows()
        NSApplication.shared.setActivationPolicy(.regular)
        let model = AppModel()
        WindowCoordinator.install(model: model)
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
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleMenuRefresh),
            name: NSWindow.didBecomeKeyNotification, object: nil)
        languageBinding = AppLanguageBinding { [weak self] in
            guard let self else { return }
            self.refreshMainMenuBindings()
            if let menu = self.statusItem?.menu { self.rebuildStatusMenu(menu) }
            self.statusItem?.button?.setAccessibilityLabel(
                String(format: appLocalized("%@菜单"), AppIdentity.displayName)
            )
        }
        AgentProjectCommands.shared.start()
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
        Task.detached(priority: .background) { try? PreparedVideoVault.application?.maintain() }
        AppLanguageSettings.shared.refreshFromPreferences()
        model?.resumeRequiredPermissionOnboardingAfterActivation()
        refreshMainMenuBindings()
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        WindowCoordinator.bringCurrentWindowFront()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !awaitingTerminationDecision else { return .terminateCancel }
        if let editor = WindowCoordinator.activeEditorModel, editor.editorMediaIsBusy {
            editor.errorMessage = "请先完成当前项目的打开、保存或导出操作。"
            return .terminateCancel
        }
        EditorMenuBridge.shared.captureLibraryPosition()
        let projectCommands = AgentProjectCommands.shared
        guard let model,
              model.phase != .setup || AgentChatModel.shared.needsTerminationWait
                || WindowCoordinator.hasRecordingProjectEditor || projectCommands.switching
                || AgentBridgeServer.shared.hasActiveRequests
        else { return .terminateNow }
        guard !model.isResolvingCompletedRecording,
              !AppDialogPresenter.isPresenting else { return .terminateCancel }
        awaitingTerminationDecision = true
        projectCommands.beginTermination()
        let owner = sender.keyWindow
        Task { @MainActor [weak self] in
            var shouldTerminate = false
            defer {
                if !shouldTerminate { projectCommands.cancelTermination() }
                self?.awaitingTerminationDecision = false
                EditorMenuBridge.shared.replyToQuit(sender, allowing: shouldTerminate)
            }
            await model.stopCaptureForTermination()
            guard await AgentChatModel.shared.prepareForTermination() else { return }
            guard await projectCommands.waitForPendingChanges() else {
                (WindowCoordinator.activeEditorModel ?? model).errorMessage = "请先完成当前项目的打开、保存或导出操作。"
                return
            }
            await model.finishingTask?.value
            await model.projectOpenTask?.value
            model.cancelPendingRecordingRestart()
            guard model.phase != .preparing, model.phase != .recording, model.phase != .finishing else { return }
            shouldTerminate = await WindowCoordinator.flushEditorsForTermination()
            if shouldTerminate, model.phase == .recordingComplete {
                let decisionOwner = owner?.isVisible == true ? owner : sender.keyWindow
                shouldTerminate = await model.confirmCompletedRecordingForTermination(relativeTo: decisionOwner)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        PreparedVideoDirectory.removeOnTermination()
        AgentChatModel.shared.closeIdleSessionsForTermination()
        if let settingsShortcutMonitor {
            NSEvent.removeMonitor(settingsShortcutMonitor)
            self.settingsShortcutMonitor = nil
        }
        mainMenuObservation?.invalidate()
        NotificationCenter.default.removeObserver(self)
        AgentProjectCommands.shared.stop()
        WindowCoordinator.shutdown()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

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
        WindowCoordinator.prepareExternalProjectPresentation()
        model?.requestOpenProject(at: URL(fileURLWithPath: path, isDirectory: true))
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let applicationName = AppIdentity.displayName
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = DogMark.menuBarImage(description: applicationName)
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
        let library = NSMenuItem(title: appLocalized("项目库"), action: #selector(openProjectLibrary(_:)), keyEquivalent: "")
        library.target = self
        menu.addItem(library)

        let recentRoot = NSMenuItem(
            title: appLocalized("最近项目"),
            action: nil,
            keyEquivalent: ""
        )
        let recentMenu = NSMenu(title: appLocalized("最近项目"))
        recentRoot.submenu = recentMenu
        menu.addItem(recentRoot)
        populateRecentProjectsSubmenu(in: menu)

        let openProjectsFolder = NSMenuItem(
            title: appLocalized("打开项目文件夹"),
            action: #selector(openProjectsFolderFromStatusItem(_:)),
            keyEquivalent: ""
        )
        openProjectsFolder.target = self
        menu.addItem(openProjectsFolder)

        let openExportsFolder = NSMenuItem(
            title: appLocalized("打开导出文件夹"),
            action: #selector(openExportsFolderFromStatusItem(_:)),
            keyEquivalent: ""
        )
        openExportsFolder.target = self
        menu.addItem(openExportsFolder)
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
            guard NSApp.modalWindow == nil, !(event.window?.firstResponder is EditorShortcutCaptureView) else { return event }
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

    private func observeMainMenu() {
        if mainMenuObservation == nil {
            mainMenuObservation = NSApp.observe(\.mainMenu) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleMenuRefresh() }
            }
        }
        let menu = NSApp.mainMenu
        guard observedMainMenu !== menu else { return }
        let center = NotificationCenter.default
        for name in [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification] {
            if let previous = observedMainMenu { center.removeObserver(self, name: name, object: previous) }
            if let menu { center.addObserver(self, selector: #selector(scheduleMenuRefresh), name: name, object: menu) }
        }
        observedMainMenu = menu
    }

    @objc private func scheduleMenuRefresh(_ notification: Notification? = nil) {
        guard !menuRefreshPending, !refreshingMenu else { return }
        if notification?.name == NSMenu.didChangeItemNotification, let menu = observedMainMenu,
           NSApp.helpMenu == nil, EditorMenuBridge.shared.hasVisibleFileMenu(in: menu) { return }
        menuRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.menuRefreshPending else { return }
            self.refreshMainMenuBindings()
        }
    }

    func refreshMainMenuBindings() {
        guard !refreshingMenu else { return }
        menuRefreshPending = false
        refreshingMenu = true
        defer { refreshingMenu = false }
        observeMainMenu()
        guard let menu = NSApp.mainMenu, menu.numberOfItems > 0 else { return }
        installApplicationMenuActions()
        EditorMenuBridge.shared.installMainMenuItems()
        installProjectMediaMenu()
        setMainMenuEditorMode(WindowCoordinator.activeEditorModel != nil)
    }

    func setMainMenuEditorMode(_ isEditor: Bool) {
        EditorMenuBridge.shared.setEditorMenuItemsVisible(isEditor)
    }

    @objc private func quitFromStatusItem(_ sender: NSMenuItem) {
        EditorMenuBridge.shared.requestQuit()
    }

    private func installProjectMediaMenu() {
        guard let mainMenu = NSApplication.shared.mainMenu else { return }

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
        guard !fileMenu.items.contains(where: {
            $0.action == #selector(exportProjectSourceMedia(_:))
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
    }

    @objc private func exportProjectSourceMedia(_ sender: NSMenuItem) {
        WindowCoordinator.activeEditorModel?.exportCurrentProjectSourceMedia()
    }

    @objc private func openProjectLibrary(_ sender: NSMenuItem) {
        ProjectLibraryWindow.shared.show()
    }

    @objc private func openProjectsFolderFromStatusItem(_ sender: NSMenuItem) {
        AppPreferences.openFolderInFinder(ProjectStore.savedProjectsFolder)
    }

    @objc private func openExportsFolderFromStatusItem(_ sender: NSMenuItem) {
        AppPreferences.openFolderInFinder(AppPreferences.exportDirectoryURL)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openProjectLibrary(_:)) {
            return ProjectLibraryWindow.shared.available
        }
        if menuItem.action == #selector(openFirstLaunchGuide(_:)) {
            return FirstLaunchGuideAccess.shared.isAvailable
        }
        guard menuItem.action == #selector(exportProjectSourceMedia(_:))
        else { return true }
        guard let model = WindowCoordinator.activeEditorModel,
              !ProjectLibraryWindow.shared.hasFocus, !model.isMediaExchangeRunning else { return false }
        return model.recordingURL != nil
    }
}
