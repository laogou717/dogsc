import AppKit
import RecorderCore
import SwiftUI

@MainActor
final class ProjectLibraryWindow: NSObject, NSWindowDelegate {
    static let shared = ProjectLibraryWindow()
    fileprivate var window: NSWindow?
    var hasFocus: Bool { window?.isKeyWindow == true || window?.attachedSheet?.isKeyWindow == true }
    var visible: Bool { window != nil }
    var available: Bool {
        guard let model = WindowCoordinator.recorderModel, !WindowCoordinator.projectChangeRequiresWaiting,
              model.phase == .setup || model.phase == .editor, !model.captureSetup.isPresentingSelection,
              !WindowCoordinator.hasRecordingProjectEditor || WindowCoordinator.activeEditorModel != nil else { return false }
        return true
    }

    func show(create: Bool = false) {
        guard available else { NSSound.beep(); return }
        EditorMenuBridge.shared.captureLibraryPosition()
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            if create { NotificationCenter.default.post(name: .libraryCreateProject, object: nil) }
            return
        }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = NSSize(width: min(1000, bounds.width-26), height: min(640, bounds.height-30))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size),
                              styleMask: [.closable, .titled, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.identifier = .init("cn.laogou.dogsc.library")
        window.title = appLocalized("项目库")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = true
        }
        window.tabbingMode = .disallowed
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.managed, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.appearance = AppPreferences.appearancePreference.appKitAppearance
        window.backgroundColor = SkyInk.sheet
        window.delegate = self
        window.contentMinSize = NSSize(width: min(805, size.width), height: min(540, size.height))
        window.setFrameOrigin(.init(x: bounds.midX - size.width/2, y: bounds.midY - size.height/2))
        let host = NSHostingView(rootView: ProjectLibraryView(create: create).appControlFocusAppearance())
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        window.contentView = host
        self.window = window
        WindowCoordinator.libraryVisibilityChanged()
        window.makeKeyAndOrderFront(nil)
    }

    /// Returning to the recorder follows the same route as the close button.
    /// A library sheet may still contain unsaved text or an import selection.
    func dismissForRecording() {
        guard let window, window.attachedSheet == nil else { return }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        WindowCoordinator.libraryVisibilityChanged()
    }

    func open(_ url: URL) {
        guard available, let model = WindowCoordinator.recorderModel else { NSSound.beep(); return }
        if WindowCoordinator.activeEditorModel?.hasOpenProject(at: url) == true {
            window?.close()
            WindowCoordinator.bringCurrentWindowFront()
            return
        }
        WindowCoordinator.prepareExternalProjectPresentation()
        model.requestOpenProject(at: url)
        window?.close()
    }

    func pick() {
        AppFilePanel.open(configure: { panel in
            panel.title = appLocalized("打开项目")
            panel.directoryURL = ProjectStore.savedProjectsFolder
            EditorImportFileTypes.configure(panel, extensions: ["dogscproject", "silkyproject"])
        }) { urls in
            if let selected = urls?.first { self.open(selected) }
        }
    }
}

extension Notification.Name {
    static let libraryCreateProject = Self("DogSC.library.createProject")
}

struct ProjectLibraryView: View {
    @ObservedObject private var index: ProjectLibraryIndex
    private let scan: @Sendable ([String]) -> [LibraryProject]
    @State private var catalog: [LibraryProject] = []
    @State private var loaded = false
    @State private var navigation: LibraryNavigation
    @State private var motion = InspectorMotion()
    @State private var drag = LibraryProjectDrag()
    @State private var selection: LibrarySelection
    private let openProject: (URL) -> Void
    @State private var scrollingShelf = false
    private var scope: LibraryScope { navigation.page.scope }
    private var grid: Bool { navigation.page.grid }
    private var sort: LibrarySort { navigation.page.sort }
    private var expanded: String? { navigation.page.expanded }
    private var search: String { navigation.page.search }
    @State private var editing: ProjectFolder?
    @State private var folderRemoval: AppDialog?
    @State private var creating: Bool
    @State private var newPackage: URL?
    @State private var displayedRevision: UInt64?
    @Environment(\.accessibilityReduceMotion) private var reduce
    @FocusState private var searching: Bool

    init(create: Bool, index: ProjectLibraryIndex = .shared, navigation: LibraryNavigation = LibraryNavigation(),
         selection: LibrarySelection = LibrarySelection(), open: @escaping (URL) -> Void = { ProjectLibraryWindow.shared.open($0) },
         scan: @escaping @Sendable ([String]) -> [LibraryProject] = { LibraryProject.scan(known: $0) }) {
        _creating = State(initialValue: create)
        _navigation = State(initialValue: navigation)
        _selection = State(initialValue: selection)
        self.openProject = open
        self.index = index
        self.scan = scan
    }

    private var heading: String {
        switch scope {
        case .home: appLocalized(query.isEmpty ? "最近打开" : "搜索结果")
        case .all: appLocalized("全部项目")
        case .recent: appLocalized("最近打开")
        case .favorites: appLocalized("已收藏")
        case .folder(let id): index.folders.first { $0.id == id }?.name ?? ""
        }
    }
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var results: [LibraryProject] {
        var items = catalog.filter { item in
            let entry = index.details(item.url)
            if scope == .favorites && !entry.favorite { return false }
            if let id = scope.folder, entry.folder != id { return false }
            return query.isEmpty || item.title.localizedCaseInsensitiveContains(query)
        }
        if scope == .home && query.isEmpty { return Array(items.prefix(8)) }
        if scope == .recent { return Array(items.prefix(20)) }
        switch sort {
        case .modified: items.sort { $0.modified > $1.modified }
        case .opened: break
        case .name: items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return items
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                if scope != .home { rail; Divider() }
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if scope == .home && (query.isEmpty || !index.folders.isEmpty) { shelf; Divider() }
                            rowTools
                            projectList
                        }
                        .padding(.horizontal, scope == .home ? 30 : 22).padding(.vertical, 19)
                        .id("library-top")
                    }
                    .id(scope)
                    .onChange(of: drag.atTopEdge) { _, nearTop in
                        guard nearTop, scope == .home, !index.folders.isEmpty,
                              drag.targets.values.contains(where: { $0.minY < 0 }) else { return }
                        withAnimation(reduce ? nil : SpringMotion.snappy) {
                            reader.scrollTo("library-top", anchor: .top)
                        }
                    }
                }
            }
            .background { gestures }
            .coordinateSpace(name: LibraryProjectDrag.space)
            // Subscribe outside the per-page scroll view. A retiring lazy
            // grid must not overwrite the next page's hit rectangles.
            .onPreferenceChange(LibraryItemFrames.self) { selection.frames = $0 }
            .onPreferenceChange(LibraryFolderFrames.self) { drag.targets = $0 }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { drag.bounds = CGRect(origin: .zero, size: $0) }
            .overlay(alignment: .topLeading) { LibraryDragPreview(drag: drag) }
        }
        .background(EditorTheme.panelSurface)
        .foregroundStyle(EditorTheme.primaryText)
        .font(.appUI(size: 13, weight: .medium))
        .buttonStyle(.plain)
        .ignoresSafeArea()
        .task(id: index.listingRevision) {
            let revision = index.listingRevision
            let paths = index.knownPaths
            let work = Task.detached(priority: .utility) { [scan] in scan(paths) }
            let records = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, revision == index.listingRevision else { return }
            catalog = records
            displayedRevision = revision
            loaded = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in index.refreshListing() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryCreateProject)) { _ in if editing == nil { creating = true } }
        .onChange(of: drag.item?.id) { _, id in
            if id != nil { searching = false; motion.fraction = 0 }
        }
        .onChange(of: selection.boxing) { _, active in
            if active { searching = false; motion.fraction = 0 }
        }
        .onChange(of: query) { _, _ in selection.clear(); drag.cancel() }
        .onChange(of: scope) { _, _ in
            selection.clear()
            drag.cancel()
            scrollingShelf = false
            motion.fraction = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in drag.cancel() }
        .sheet(isPresented: $creating, onDismiss: {
            guard let url = newPackage else { return }
            newPackage = nil
            index.refreshListing()
            ProjectLibraryWindow.shared.open(url)
        }) {
            NewProjectSheet(folder: scope.folder) { newPackage = $0 }
        }
        .sheet(item: $editing) { folder in
            EditFolderSheet(folder: folder, sample: members(folder).first)
        }
        .appDialog($folderRemoval)
    }

    private func confirmRemoval(of folder: ProjectFolder) {
        folderRemoval = Self.removalDialog(for: folder, index: index, navigation: navigation)
    }

    static func removalDialog(for folder: ProjectFolder, index: ProjectLibraryIndex, navigation: LibraryNavigation) -> AppDialog {
        AppDialog(
            title: "移除文件夹？",
            message: "项目会保留在「全部项目」中，磁盘上的文件不会移动或删除。",
            itemTitle: folder.name,
            actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "remove", title: "移除", role: .destructive) { _ in
                    guard let current = index.folders.first(where: { $0.id == folder.id }) else { return }
                    navigation.removed(folder: current.id)
                    index.remove(current)
                }
            ])
    }

    @ViewBuilder private var gestures: some View {
        if editing == nil && !creating && folderRemoval == nil {
            EditorInspectorNavigationGestures(
                motion: motion, canGoBack: navigation.canGoBack && drag.item == nil && !selection.boxing,
                canGoForward: navigation.canGoForward && drag.item == nil && !selection.boxing, canEscape: drag.item != nil,
                onBack: { if drag.item != nil { drag.cancel() } else { navigation.back() } },
                onForward: navigation.forward, onSwipe: handleSwipe,
                swipeWidth: 360, reservesHorizontalScroll: scrollingShelf
            )
        }
    }

    private func handleSwipe(_ event: InspectorSwipeEvent) {
        guard !drag.isDragging, !selection.boxing else { motion.fraction = 0; return }
        switch event {
        case let .progress(direction, fraction):
            if direction == .back && navigation.canGoBack { motion.fraction = fraction }
            if direction == .forward && navigation.canGoForward { motion.fraction = -fraction }
        case let .ended(direction, commit):
            withAnimation(reduce ? nil : SpringMotion.settle) { motion.fraction = 0 }
            if commit {
                if direction == .back { navigation.back() } else { navigation.forward() }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 15) {
            EditorWindowButtons { ProjectLibraryWindow.shared.window }
            Button { navigation.visit(.home); navigation.page.search = "" } label: {
                HStack(spacing: 8) {
                    AppLineIcon(kind: .projects, size: 17)
                    Text(appLocalized("项目库")).font(.appUI(size: 16, weight: .semibold))
                }
            }.help(appLocalized("返回项目库"))
            LibraryHistoryButtons(navigation: navigation, motion: motion).disabled(drag.item != nil)
            Spacer()
            HStack(spacing: 6) {
                AppLineIcon(kind: .search, size: 17)
                TextField(appLocalized("搜索项目"), text: $navigation.page.search).textFieldStyle(.plain).focused($searching)
                if !search.isEmpty { Button { navigation.page.search = "" } label: { AppLineIcon(kind: .clear, size: 16) }.accessibilityLabel(appLocalized("清除搜索")) }
            }.foregroundStyle(EditorTheme.secondaryText).padding(.horizontal, 10).frame(width: 176, height: 31)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9))
            Button { ProjectLibraryWindow.shared.pick() } label: {
                LibraryLabel(appLocalized("打开项目"), .folder)
            }
            Button { creating = true } label: {
                LibraryLabel(appLocalized("新建项目"), .plus).libraryPrimary()
            }.accessibilityIdentifier("library.newProject")
        }.padding(.trailing, 19).frame(height: 57)
            .background(EditorWindowChromeInteraction())
    }

    private var shelf: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(appLocalized("文件夹")).font(.appUI(size: 17, weight: .semibold))
                Spacer()
                Button { editing = ProjectFolder() } label: {
                    LibraryLabel(appLocalized("新建文件夹"), .folderAdd)
                }.foregroundStyle(EditorTheme.secondaryText).accessibilityIdentifier("library.newFolder")
            }
            if index.folders.isEmpty {
                Button { editing = ProjectFolder() } label: {
                    HStack(spacing: 26) {
                        ProjectFolderIcon(folder: ProjectFolder(), width: 118)
                        VStack(alignment: .leading, spacing: 7) {
                            Text(appLocalized("创建第一个文件夹")).font(.appUI(size: 15, weight: .semibold))
                            Text(appLocalized("用贴纸和颜色区分系列，拖入项目即可归类。")).foregroundStyle(EditorTheme.secondaryText)
                        }
                        Spacer()
                        AppLineIcon(kind: .plusCircle, size: 26).foregroundStyle(EditorTheme.focus)
                    }.padding(.horizontal, 26).padding(.vertical, 12)
                    .background(EditorTheme.groupSurface, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
                }
            } else {
                GeometryReader { viewport in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 16) {
                            ForEach(index.folders) { folder in folderButton(folder, compact: false) }
                        }.padding(.vertical, 11)
                    }.scrollIndicators(.automatic)
                    .onHover { inside in
                        scrollingShelf = inside && CGFloat(index.folders.count * 218 - 16) > viewport.size.width
                    }
                }.frame(height: 204)
            }
        }
    }

    private var rail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                side(.home, "项目库", .libraryHome)
                side(.all, "全部项目", .projectCards)
                side(.recent, "最近打开", .clock)
                side(.favorites, "已收藏", .star)
                Divider().padding(.vertical, 10).padding(.horizontal, 11)
                HStack {
                    Text(appLocalized("文件夹"))
                    Spacer()
                    Button { editing = ProjectFolder() } label: { AppLineIcon(kind: .plus, size: 17) }.help(appLocalized("新建文件夹"))
                }.padding(.horizontal, 21).foregroundStyle(EditorTheme.secondaryText).frame(height: 32)
                ForEach(index.folders) { folder in folderButton(folder, compact: true) }
            }.padding(.vertical, 9)
        }.frame(width: 188).background(EditorTheme.toolSurface)
    }

    private func side(_ key: LibraryScope, _ title: String, _ glyph: AppLineIcon.Kind) -> some View {
        Button { navigation.visit(key) } label: {
            LibraryLabel(appLocalized(title), glyph, size: 18).padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 33, alignment: .leading)
                .background(scope == key ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 11).padding(.vertical, 2).contentShape(Rectangle())
                .foregroundStyle(scope == key ? EditorTheme.focus : EditorTheme.bodyText)
        }
    }

    private func members(_ folder: ProjectFolder) -> [LibraryProject] {
        catalog.filter { index.details($0.url).folder == folder.id }
    }

    private func folderButton(_ folder: ProjectFolder, compact: Bool) -> some View {
        let items = members(folder)
        return LibraryFolderTile(folder: folder, sample: items.first, count: items.count, compact: compact,
                                 selected: scope.folder == folder.id,
                                 open: { navigation.visit(.folder(folder.id)) },
                                 edit: { editing = folder }, remove: { confirmRemoval(of: folder) }, drag: drag)
    }

    private var rowTools: some View {
        HStack(spacing: 16) {
            Text(verbatim: heading).font(.appUI(size: 17, weight: .semibold)).lineLimit(1)
            LibrarySelectionCount(selection: selection)
            Spacer()
            if scope != .home && scope != .recent {
                Menu {
                    Picker(appLocalized("排序"), selection: $navigation.page.sort) {
                        ForEach(LibrarySort.allCases, id: \.self) { Text(appLocalized($0.rawValue)).tag($0) }
                    }
                } label: {
                    Label {
                        Text(appLocalized(sort.rawValue))
                    } icon: {
                        if let icon = EditorSymbolImage.image(.chevronDown, size: 13) { Image(nsImage: icon) }
                    }
                }.fixedSize().menuStyle(.borderlessButton).menuIndicator(.hidden)
            }
            HStack(spacing: 0) {
                ForEach([true, false], id: \.self) { tile in
                    let label = appLocalized(tile ? "网格" : "剪辑轨迹")
                    Button { navigation.page.grid = tile } label: {
                        AppLineIcon(kind: tile ? .cardGrid : .editTrace, size: 16)
                            .frame(width: 34, height: 26)
                            .foregroundStyle(tile == grid ? EditorTheme.primaryText : EditorTheme.secondaryText)
                            .contentShape(Rectangle())
                    }.appSelectionAnchor(tile == grid)
                    .help(label).accessibilityLabel(label).accessibilityAddTraits(tile == grid ? .isSelected : [])
                }
            }.appSegmentedThumb(grid)
            .padding(2).background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 9))
            if scope == .home {
                Button { navigation.visit(.all) } label: { LibraryLabel(appLocalized("查看全部"), .chevron) }
                    .foregroundStyle(EditorTheme.focus)
            }
        }
    }

    private var emptyIcon: AppLineIcon.Kind {
        if !query.isEmpty { return .search }
        if scope == .favorites { return .star }
        return scope.folder == nil ? .projectCards : .projectFolder
    }

    private var projectList: some View {
        let items = results
        return projectContent(items)
            .background {
                LibrarySelectionInput(selection: selection, drag: drag, navigation: navigation, onSwipe: handleSwipe,
                                      focusResults: { searching = false }) { id in
                    if let item = items.first(where: { $0.id == id }) { openProject(item.url) }
                }
            }
            .overlay(alignment: .topLeading) { LibrarySelectionBox(selection: selection) }
            .coordinateSpace(name: LibrarySelection.space)
            .onChange(of: items.map(\.id), initial: true) { _, ids in
                if drag.item != nil, !drag.ids.isSubset(of: ids) { drag.cancel() }
                selection.show(ids)
            }
    }

    @ViewBuilder private func projectContent(_ items: [LibraryProject]) -> some View {
        if !loaded { ProgressView().frame(maxWidth: .infinity) }
        else if items.isEmpty {
            VStack(spacing: 13) {
                AppLineIcon(kind: emptyIcon, size: 36)
                    .foregroundStyle(EditorTheme.secondaryText)
                Text(appLocalized(!query.isEmpty ? "没有匹配的项目" : scope == .favorites ? "暂无收藏" : "暂无项目"))
                if query.isEmpty && scope != .favorites {
                    Button(appLocalized("新建项目")) { creating = true }.foregroundStyle(EditorTheme.focus)
                    if scope.folder != nil { Button(appLocalized("从全部项目添加")) { navigation.visit(.all) } }
                }
            }.foregroundStyle(EditorTheme.secondaryText).frame(maxWidth: .infinity).padding(.vertical, 50)
        } else {
            LazyVGrid(columns: grid ? [GridItem(.adaptive(minimum: 198), spacing: 19)] : [GridItem(.flexible())],
                      spacing: grid ? 24 : 0) {
                ForEach(items) { item in
                    LibraryTile(item: item, grid: grid, expanded: !grid && expanded == item.id,
                                expand: {
                        withAnimation(reduce ? nil : .snappy(duration: 0.25)) {
                            navigation.page.expanded = !grid && expanded == item.id ? nil : item.id
                            navigation.page.grid = false
                        }
                    }, index: index, drag: drag, selection: selection, openProject: openProject, move: { ids, folder in
                        guard displayedRevision == index.listingRevision else { return }
                        index.moveProjects(ids: ids, in: items, to: folder)
                    }).id(item.url.path + String(item.modified.timeIntervalSince1970))
                }
            }
        }
    }
}

extension View {
    func libraryPrimary() -> some View {
        self.font(.appUI(size: 13, weight: .semibold)).foregroundStyle(EditorTheme.onAccentFill)
            .padding(.horizontal, 14).frame(height: 33)
            .background(EditorTheme.accent, in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Match the editor's drawn controls, including their optical width in lists.
struct LibraryLabel: View {
    let text: String
    let icon: AppLineIcon.Kind
    let size: CGFloat

    init(_ text: String, _ icon: AppLineIcon.Kind, size: CGFloat = 16) {
        self.text = text
        self.icon = icon
        self.size = size
    }

    var body: some View {
        HStack(spacing: 7) {
            AppLineIcon(kind: icon, size: size)
            Text(verbatim: text)
        }
    }
}

private struct LibrarySelectionCount: View {
    let selection: LibrarySelection
    var body: some View {
        if selection.ids.count > 1 {
            Text(String(format: appLocalized("已选 %lld 项"), Int64(selection.ids.count)))
                .font(.appUI(size: 12, weight: .medium)).monospacedDigit()
                .foregroundStyle(EditorTheme.focus).lineLimit(1)
        }
    }
}
