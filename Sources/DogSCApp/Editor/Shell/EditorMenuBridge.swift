import AppKit
import Combine

@MainActor
final class EditorMenuBridge: NSObject, NSMenuItemValidation {
    static let shared = EditorMenuBridge()

    private let fileMenuIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu"
    )
    private let editMenuIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.edit-menu"
    )
    private let foldersSeparatorIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.folders-separator"
    )
    private let openProjectsFolderItemIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.open-projects-folder"
    )
    private let openExportsFolderItemIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.open-exports-folder"
    )
    private let projectMediaSeparatorIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.project-media-separator"
    )
    private let exportProjectMediaItemIdentifier = NSUserInterfaceItemIdentifier(
        "cn.laogou.dogsc.file-menu.export-project-media"
    )

    private weak var editorUndoManager: UndoManager?
    private weak var editorStore: EditorStore?
    private(set) var isEditorActive = false

    let importRecordingRequest = PassthroughSubject<Void, Never>()
    let exportRequest = PassthroughSubject<Void, Never>()
    let shortcutCheatsheetRequest = PassthroughSubject<Void, Never>()
    let toggleLibraryRequest = PassthroughSubject<Void, Never>()
    let toggleInspectorRequest = PassthroughSubject<Void, Never>()
    let revealLibraryRequest = PassthroughSubject<Void, Never>()
    let showAssistantRequest = PassthroughSubject<Void, Never>()
    let recentProjectsRequest = PassthroughSubject<Void, Never>()
    let toggleRecorderRequest = PassthroughSubject<Void, Never>()
    let quickPromptRequest = PassthroughSubject<Void, Never>()
    @MainActor final class QuitPreparation {
        var isDismissingPanel = false
    }
    let prepareForQuit = PassthroughSubject<QuitPreparation, Never>()
    private var pendingQuit: QuitPreparation?

    func requestQuit(terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }) {
        guard pendingQuit == nil else { return }
        let preparation = QuitPreparation()
        pendingQuit = preparation
        if isEditorActive { prepareForQuit.send(preparation) }

        Timer.scheduledTimer(withTimeInterval: preparation.isDismissingPanel ? 0.2 : 0, repeats: false) { [self] _ in
            MainActor.assumeIsolated {
                guard pendingQuit === preparation else { return }
                terminate()
                if pendingQuit === preparation { pendingQuit = nil }
            }
        }
    }

    func replyToQuit(_ application: NSApplication, allowing termination: Bool) {
        application.reply(toApplicationShouldTerminate: termination)
        if !termination { pendingQuit = nil }
    }

    func attachEditor(undoManager: UndoManager?, store: EditorStore? = nil) {
        editorUndoManager = undoManager
        if let store { editorStore = store }
        isEditorActive = true
        setEditorMenuItemsVisible(true)
    }

    func captureLibraryPosition() {
        guard let editorStore, let model = WindowCoordinator.activeEditorModel,
              let package = model.currentSession?.packageURL else { return }
        model.playheadHistory.entry(for: package, createdAt: model.project.createdAt)
            .remember(editorStore.playheadTime(), duration: editorStore.outputDuration())
    }

    func detachEditor(undoManager: UndoManager?) {
        guard editorUndoManager === undoManager else { return }
        editorUndoManager = nil
        editorStore = nil
        isEditorActive = false
        setEditorMenuItemsVisible(false)
    }

    func hasVisibleFileMenu(in menu: NSMenu) -> Bool {
        guard let file = menu.items.first(where: { $0.identifier == fileMenuIdentifier }) else { return false }
        return !file.isHidden && file.title == appLocalized("文件")
            && file.submenu?.items.contains { $0.action == #selector(openProjectFromMenu(_:)) } == true
    }

    func installMainMenuItems() {
        guard let mainMenu = NSApplication.shared.mainMenu, mainMenu.numberOfItems > 0 else { return }
        removeUnavailableHelpMenu(from: mainMenu)
        if !mainMenu.items.contains(where: { $0.identifier == fileMenuIdentifier }) {
            let fileMenu = NSMenu(title: appLocalized("文件"))
            fileMenu.addItem(makeItem(
                title: "打开项目…",
                action: #selector(openProjectFromMenu(_:)),
                keyEquivalent: "o"
            ))
            fileMenu.addItem(makeItem(
                title: "导出成片…",
                action: #selector(exportFromMenu(_:)),
                keyEquivalent: "e"
            ))
            let root = NSMenuItem(title: appLocalized("文件"), action: nil, keyEquivalent: "")
            root.identifier = fileMenuIdentifier
            root.submenu = fileMenu
            mainMenu.insertItem(root, at: 1)
        }
        if let root = mainMenu.items.first(where: { $0.identifier == fileMenuIdentifier }) {
            root.isHidden = false
            root.title = appLocalized("文件")
            root.submenu?.title = root.title
            root.submenu?.items.first(where: {
                $0.action == #selector(openProjectFromMenu(_:))
            })?.title = appLocalized("打开项目…")
            root.submenu?.items.first(where: {
                $0.action == #selector(exportFromMenu(_:))
            })?.title = appLocalized("导出成片…")
        }
        if let fileMenu = mainMenu.items.first(where: { $0.identifier == fileMenuIdentifier })?.submenu {
            let action = #selector(importRecordingFromMenu(_:))
            if let existing = fileMenu.items.first(where: { $0.action == action }) {
                existing.title = appLocalized("导入录屏项目…")
            } else {
                let item = makeItem(title: "导入录屏项目…", action: action, keyEquivalent: "i")
                item.keyEquivalentModifierMask = [.command, .option]
                fileMenu.insertItem(item, at: min(1, fileMenu.items.count))
            }
            let libraryActions: [(String, Selector, String)] = [
                ("新建项目…", #selector(newLibraryProject(_:)), "n"),
                ("项目库", #selector(openLibrary(_:)), "")
            ]
            for (offset, command) in libraryActions.enumerated() {
                if let item = fileMenu.items.first(where: { $0.action == command.1 }) {
                    item.title = appLocalized(command.0)
                } else {
                    fileMenu.insertItem(makeItem(title: command.0, action: command.1, keyEquivalent: command.2), at: offset)
                }
            }
            installFolderShortcuts(in: fileMenu)
        }
        installEditItems(in: mainMenu)
        localizeStandardMenuItems(in: mainMenu)
    }

    private func installFolderShortcuts(in fileMenu: NSMenu) {
        if let existingProjects = fileMenu.items.first(where: { $0.identifier == openProjectsFolderItemIdentifier }) {
            existingProjects.title = appLocalized("打开项目文件夹")
        }
        if let existingExports = fileMenu.items.first(where: { $0.identifier == openExportsFolderItemIdentifier }) {
            existingExports.title = appLocalized("打开导出文件夹")
        }
        guard !fileMenu.items.contains(where: { $0.identifier == openProjectsFolderItemIdentifier }) else {
            return
        }
        let insertionIndex = fileMenu.items.firstIndex(where: {
            $0.identifier == projectMediaSeparatorIdentifier
        }) ?? fileMenu.items.count
        let separator = NSMenuItem.separator()
        separator.identifier = foldersSeparatorIdentifier
        let projectsItem = makeItem(
            title: "打开项目文件夹",
            action: #selector(openProjectsFolderFromMenu(_:)),
            keyEquivalent: ""
        )
        projectsItem.identifier = openProjectsFolderItemIdentifier
        let exportsItem = makeItem(
            title: "打开导出文件夹",
            action: #selector(openExportsFolderFromMenu(_:)),
            keyEquivalent: ""
        )
        exportsItem.identifier = openExportsFolderItemIdentifier
        fileMenu.insertItem(separator, at: insertionIndex)
        fileMenu.insertItem(projectsItem, at: insertionIndex + 1)
        fileMenu.insertItem(exportsItem, at: insertionIndex + 2)
    }

    @objc private func openProjectsFolderFromMenu(_ sender: Any?) {
        AppPreferences.openFolderInFinder(ProjectStore.savedProjectsFolder)
    }

    @objc private func openExportsFolderFromMenu(_ sender: Any?) {
        AppPreferences.openFolderInFinder(AppPreferences.exportDirectoryURL)
    }

    func setEditorMenuItemsVisible(_ isVisible: Bool) {
        guard let mainMenu = NSApplication.shared.mainMenu else { return }

        mainMenu.items.first(where: {
            $0.identifier == editMenuIdentifier
        })?.isHidden = !isVisible

        if let fileMenu = mainMenu.items.first(where: {
            $0.identifier == fileMenuIdentifier
        })?.submenu {
            fileMenu.items.first(where: {
                $0.action == #selector(exportFromMenu(_:))
            })?.isHidden = !isVisible
            fileMenu.items.first(where: {
                $0.action == #selector(importRecordingFromMenu(_:))
            })?.isHidden = !isVisible
            for identifier in [
                projectMediaSeparatorIdentifier,
                exportProjectMediaItemIdentifier,
            ] {
                fileMenu.items.first(where: {
                    $0.identifier == identifier
                })?.isHidden = !isVisible
            }
        }
        let fullScreenAction = #selector(NSWindow.toggleFullScreen(_:))
        mainMenu.items.first(where: { root in
            root.submenu !== NSApplication.shared.windowsMenu
                && (root.submenu?.items.contains(where: {
                    $0.action == fullScreenAction
                }) == true
                    || ["显示", "View"].contains(root.title)
                    || ["显示", "View"].contains(root.submenu?.title ?? ""))
        })?.isHidden = !isVisible

        if let windowsMenu = NSApplication.shared.windowsMenu {
            mainMenu.items.first(where: {
                $0.submenu === windowsMenu
            })?.isHidden = !isVisible
        }

    }

    private func removeUnavailableHelpMenu(from mainMenu: NSMenu) {
        let showHelpSelector = #selector(NSApplication.showHelp(_:))
        let generatedHelpMenu = NSApplication.shared.helpMenu
        let generatedHelpRoots = mainMenu.items.dropFirst().filter { root in
            guard let submenu = root.submenu else { return false }
            return submenu === generatedHelpMenu
                || submenu.items.contains(where: { $0.action == showHelpSelector })
                || ["帮助", "Help"].contains(submenu.title)
                || ["帮助", "Help"].contains(root.title)
        }
        NSApplication.shared.helpMenu = nil
        for root in generatedHelpRoots {
            mainMenu.removeItem(root)
        }
    }

    private func installEditItems(in mainMenu: NSMenu) {
        let undoSelector = Selector(("undo:"))
        let redoSelector = Selector(("redo:"))
        let existingRoot = mainMenu.items.first { root in
            guard let submenu = root.submenu else { return false }
            return root.identifier == editMenuIdentifier
                || submenu.items.contains(where: { item in
                    item.action == undoSelector
                        || item.action == redoSelector
                        || item.action == #selector(undoFromMenu(_:))
                        || item.action == #selector(redoFromMenu(_:))
                })
        }

        let root: NSMenuItem
        let editMenu: NSMenu
        if let existingRoot, let existingMenu = existingRoot.submenu {
            root = existingRoot
            editMenu = existingMenu
        } else {
            editMenu = NSMenu(title: appLocalized("编辑"))
            root = NSMenuItem(title: appLocalized("编辑"), action: nil, keyEquivalent: "")
            root.submenu = editMenu
            mainMenu.insertItem(root, at: min(2, mainMenu.items.count))
        }
        root.identifier = editMenuIdentifier
        root.title = appLocalized("编辑")
        editMenu.title = root.title

        let undoItem = editMenu.items.first { item in
            item.action == undoSelector || item.action == #selector(undoFromMenu(_:))
        } ?? {
            let item = makeItem(
                title: "撤销",
                action: #selector(undoFromMenu(_:)),
                keyEquivalent: "z"
            )
            editMenu.insertItem(item, at: 0)
            return item
        }()
        configure(
            undoItem,
            title: "撤销",
            action: #selector(undoFromMenu(_:)),
            keyEquivalent: "z",
            modifiers: [.command]
        )

        let redoItem = editMenu.items.first { item in
            item.action == redoSelector || item.action == #selector(redoFromMenu(_:))
        } ?? {
            let item = makeItem(
                title: "重做",
                action: #selector(redoFromMenu(_:)),
                keyEquivalent: "z",
                modifiers: [.command, .shift]
            )
            editMenu.insertItem(item, at: min(1, editMenu.items.count))
            return item
        }()
        configure(
            redoItem,
            title: "重做",
            action: #selector(redoFromMenu(_:)),
            keyEquivalent: "z",
            modifiers: [.command, .shift]
        )
    }

    private func localizeStandardMenuItems(in mainMenu: NSMenu) {
        let actionKeys: [String: String] = [
            "cut:": "剪切", "copy:": "拷贝", "paste:": "粘贴", "selectAll:": "全选",
            "hideOtherApplications:": "隐藏其他", "unhideAllApplications:": "显示全部",
            "performMiniaturize:": "最小化", "performZoom:": "缩放",
            "arrangeInFront:": "前置所有窗口",
        ]
        func refresh(_ menu: NSMenu) {
            for item in menu.items {
                if let action = item.action {
                    let selector = NSStringFromSelector(action)
                    if let key = actionKeys[selector] { item.title = appLocalized(key) }
                    if selector == "hide:" {
                        item.title = String(format: appLocalized("隐藏%@"), AppIdentity.displayName)
                    }
                    if selector == "toggleFullScreen:" {
                        item.title = appLocalized(NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
                            ? "退出全屏" : "进入全屏")
                    }
                }
                if let submenu = item.submenu {
                    if submenu === NSApp.servicesMenu { item.title = appLocalized("服务") }
                    if submenu === NSApp.windowsMenu {
                        item.title = appLocalized("窗口")
                    } else if submenu.items.contains(where: {
                        $0.action == #selector(NSWindow.toggleFullScreen(_:))
                    }) {
                        item.title = appLocalized("显示")
                    }
                    refresh(submenu)
                }
            }
        }
        refresh(mainMenu)
    }

    private func configure(
        _ item: NSMenuItem,
        title: String,
        action: Selector,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags
    ) {
        item.title = appLocalized(title)
        item.target = self
        item.action = action
        item.keyEquivalent = keyEquivalent
        item.keyEquivalentModifierMask = modifiers
    }

    private func makeItem(
        title: String,
        action: Selector,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let item = NSMenuItem(title: appLocalized(title), action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    @objc private func newLibraryProject(_ sender: NSMenuItem) { ProjectLibraryWindow.shared.show(create: true) }
    @objc private func openLibrary(_ sender: NSMenuItem) { ProjectLibraryWindow.shared.show() }

    @objc private func openProjectFromMenu(_ sender: NSMenuItem) {
        WindowCoordinator.openProjectFromMenu()
    }

    @objc private func importRecordingFromMenu(_ sender: NSMenuItem) { importRecordingRequest.send() }

    @objc private func exportFromMenu(_ sender: NSMenuItem) {
        exportRequest.send()
    }

    private var activeEditableTextUndoManager: UndoManager? {
        guard let textView = NSApplication.shared.keyWindow?.firstResponder as? NSTextView,
              textView.isEditable,
              let textUndoManager = textView.undoManager,
              textUndoManager !== editorUndoManager else {
            return nil
        }
        return textUndoManager
    }

    @objc private func undoFromMenu(_ sender: NSMenuItem) {
        if let textUndo = activeEditableTextUndoManager, textUndo.canUndo {
            textUndo.undo()
            return
        }
        editorStore?.prepareForUserUndoOrRedo()
        editorUndoManager?.undo()
    }

    @objc private func redoFromMenu(_ sender: NSMenuItem) {
        if let textUndo = activeEditableTextUndoManager, textUndo.canRedo {
            textUndo.redo()
            return
        }
        editorStore?.prepareForUserUndoOrRedo()
        editorUndoManager?.redo()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoFromMenu(_:)):
            if let textUndo = activeEditableTextUndoManager, textUndo.canUndo {
                menuItem.title = appLocalized("撤销")
                return true
            }
            guard !ProjectLibraryWindow.shared.hasFocus else { return false }
            if let pendingName = editorStore?.pendingAgentUndoActionName, !pendingName.isEmpty {
                menuItem.title = String(format: appLocalized("撤销“%@”"), appLocalized(pendingName))
                return true
            }
            if let name = editorUndoManager?.undoActionName, !name.isEmpty {
                menuItem.title = String(format: appLocalized("撤销“%@”"), appLocalized(name))
            } else {
                menuItem.title = appLocalized("撤销")
            }
            return editorUndoManager?.canUndo ?? false
        case #selector(redoFromMenu(_:)):
            if let textUndo = activeEditableTextUndoManager, textUndo.canRedo {
                menuItem.title = appLocalized("重做")
                return true
            }
            guard !ProjectLibraryWindow.shared.hasFocus else { return false }
            if let name = editorUndoManager?.redoActionName, !name.isEmpty {
                menuItem.title = String(format: appLocalized("重做“%@”"), appLocalized(name))
            } else {
                menuItem.title = appLocalized("重做")
            }
            return editorUndoManager?.canRedo ?? false
        case #selector(exportFromMenu(_:)), #selector(importRecordingFromMenu(_:)):
            return isEditorActive && !ProjectLibraryWindow.shared.hasFocus
        case #selector(newLibraryProject(_:)), #selector(openLibrary(_:)):
            return ProjectLibraryWindow.shared.available
        case #selector(openProjectFromMenu(_:)):
            return true
        default:
            return true
        }
    }
}
