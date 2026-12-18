import AVFoundation
import AppKit
import ImageIO
import os
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

private struct LibraryPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

private struct BinMotionSizeKey: EnvironmentKey {
    static let defaultValue = CGSize(width: 320, height: 180)
}

extension EnvironmentValues {
    fileprivate var binMotionSize: CGSize {
        get { self[BinMotionSizeKey.self] }
        set { self[BinMotionSizeKey.self] = newValue }
    }

    var libraryPageActive: Bool {
        get { self[LibraryPageActiveKey.self] }
        set { self[LibraryPageActiveKey.self] = newValue }
    }
}

/// Match the sample's shelf replacement without rebuilding the cached scroll views.
/// The departing page stays put until invisible. Only the arriving page moves.
private struct LibraryPageReveal: ViewModifier {
    let active: Bool
    let reduced: Bool
    private static let enter = Animation.timingCurve(0.19, 0.78, 0.22, 1, duration: 0.18).delay(0.065)
    private static let leave = Animation.easeOut(duration: 0.075)
    private static let reset = Animation.linear(duration: 0).delay(0.075)

    func body(content: Content) -> some View {
        content
            .animation(reduced ? nil : (active ? Self.enter : Self.reset)) { layer in
                layer.offset(y: active || reduced ? 0 : 4)
            }
            .animation(reduced ? nil : (active ? Self.enter : Self.leave)) { layer in
                layer.opacity(active ? 1 : 0)
            }
    }
}

/// The left library keeps each page's scroll position and draft after its first visit.
struct EditorLibraryPanel: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.editorStore === rhs.editorStore && lhs.mediaSession === rhs.mediaSession && lhs.restingClock === rhs.restingClock
        }
    }
    enum Page: String, CaseIterable, Identifiable {
        case media = "素材"
        case layers = "图层"
        case subtitles = "字幕"
        case sound = "声音"
        case movement = "运镜"
        case ai = "AI"
        var id: String { rawValue }
        var title: String { appLocalized(self == .ai ? "助手" : rawValue) }
    }

    static let pageKey = "editor.libraryPanel.page"
    static func lastPage(in defaults: UserDefaults = .standard) -> Page {
        let raw = defaults.string(forKey: pageKey) ?? ""
        // Older projects used 文本 for the subtitle editor.
        return raw == "文本" ? .subtitles : Page(rawValue: raw) ?? .media
    }

    static func remember(_ page: Page, in defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: pageKey) != page.rawValue else { return }
        defaults.set(page.rawValue, forKey: pageKey)
    }

    let editorStore: EditorStore
    var mediaSession: EditorMediaSession?
    var restingClock: EditorPlaybackRestingClock?
    let command: (EditorShelfCommand) -> Void
    let onCollapse: () -> Void
    @State private var isDropTargeted = false
    @State private var openFolderID: UUID?
    @State private var searching = false
    // An already visible page does not need a second layout to record
    // its first visit. Consult the set next time the selection changes.
    private final class Visits { var pages: Set<Page> = [] }
    @State private var visits = Visits()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motionSize: CGSize {
        let project = editorStore.project
        let source = project.canvas.resolvedFixedAspectRatio == nil
            ? mediaSession?.canvasSourceSize(for: project) : nil
        return MediaThumbnailCache.motionSize(canvas: project.canvas, source: source)
    }

    private var page: Page { editorStore.libraryPage }

    var body: some View {
        HStack(spacing: 0) {
            EditorLibraryRail(selected: page) { item in
                if item == page { onCollapse() } else { editorStore.libraryPage = item }
            }
            Rectangle().fill(EditorTheme.hairline).frame(width: 1)
            pageContent
        }
    }

    private var pageContent: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(EditorTheme.hairline).frame(height: 1)
            ZStack {
                pageLayer(.media) {
                    VStack(spacing: 0) {
                        EditorMediaLibrary(editorStore: editorStore,
                                           projectAssets: editorStore.projectBinAssets,
                                           projectFolders: editorStore.project.timeline.mediaFolders,
                                           openFolderID: $openFolderID,
                                           searching: $searching,
                                           recordingSources: editorStore.project.sources,
                                           mediaRevealID: editorStore.mediaRevealID,
                                           isActive: page == .media,
                                           importDrop: importDrop,
                                           onImport: importFiles)
                        .equatable()
                        .environment(\.binMotionSize, motionSize)
                        .overlay(alignment: .bottom) { EditorLibraryRemovalNotice() }
                        if !editorStore.project.sources.isEmpty || !editorStore.previewProject.timeline.mediaAssets.isEmpty || !AssetLibrary.shared.entries.isEmpty {
                            EditorMediaBottomBar(editorStore: editorStore)
                        }
                    }
                }
                ForEach([Page.layers, .sound, .movement]) { item in
                    pageLayer(item) {
                        EditorClipShelf(page: item, store: editorStore, session: mediaSession,
                                        clock: restingClock, command: command)
                    }
                }
                pageLayer(.subtitles) {
                    ScrollView {
                        EditorTextLibrary(editorStore: editorStore) { editorStore.libraryPage = .ai }.padding(12)
                    }
                    .scrollIndicators(.never)
                }
                pageLayer(.ai) {
                    // The conversation owns its scrolling and keeps the
                    // composer pinned to the bottom.
                    EditorAIInspector()
                }
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.group, style: .continuous)
                        .strokeBorder(EditorTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                        .background(RoundedRectangle(cornerRadius: EditorInterfaceRadius.group, style: .continuous).fill(EditorTheme.selectionWash))
                        .overlay(
                            Text(appLocalized(page == .ai ? "松开作为参考附件" : "松开即可导入"))
                                .font(.appUI(size: 14, weight: .semibold))
                                .foregroundStyle(EditorTheme.primaryText)
                        )
                        .padding(8)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .clipped()
            .animation(SpringMotion.standard, value: isDropTargeted)
        }
        .background(EditorTheme.panelSurface)
        // One drop target for the whole panel: on the AI page files become
        // reference attachments, everywhere else they join the media bin.
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            let toChat = page == .ai
            if !toChat {
                let destination = page == .media ? openFolderID : nil
                return importDrop(providers, destination: destination)
            }
            for provider in providers {
                if provider.canLoadObject(ofClass: URL.self) {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        Task { @MainActor in
                            AgentChatModel.shared.attach([url])
                        }
                    }
                } else if toChat, provider.canLoadObject(ofClass: NSImage.self) {
                    _ = provider.loadObject(ofClass: NSImage.self) { image, _ in
                        guard let image = image as? NSImage else { return }
                        Task { @MainActor in AgentChatModel.shared.attach(image: image) }
                    }
                }
            }
            return true
        }
    }

    private func pageLayer<Content: View>(_ item: Page, @ViewBuilder content: () -> Content) -> some View {
        let active = item == page
        // Keep the animated viewport in the hierarchy even before the first visit.
        // Only the page inside it is lazy. Never animate the grid or scroll layout.
        return Color.clear
            .overlay(alignment: .topLeading) {
                if active || visits.pages.contains(item) {
                    content()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .environment(\.libraryPageActive, active)
                        .transition(.identity)
                        .onAppear { visits.pages.insert(item) }
                }
            }
            .geometryGroup()
            .modifier(LibraryPageReveal(active: active, reduced: reduceMotion))
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text(page.title)
                .font(EditorTypography.pageTitle)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : SpringMotion.fade, value: page)
                .foregroundStyle(EditorTheme.primaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
            if page == .media {
                Button {
                    withAnimation(SpringMotion.wash) { searching.toggle() }
                } label: {
                    AppLineIcon(kind: .search, size: 16)
                        .foregroundStyle(searching ? EditorTheme.focus : EditorTheme.bodyText)
                        .frame(width: 26, height: 26)
                        .background(searching ? EditorTheme.selectionWash : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .keyboardShortcut("f", modifiers: .command)
                .help(appLocalized("搜索素材") + "  ⌘F")
                .accessibilityLabel(appLocalized("搜索素材"))
                .accessibilityAddTraits(searching ? .isSelected : [])
                .accessibilityIdentifier("editor.library.search")
                Button(action: importFiles) {
                    AppLineIcon(kind: .plus, size: 16)
                        .frame(width: 26, height: 26)
                        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.editorToolbarPress)
                .help(appLocalized("导入素材"))
                .accessibilityLabel(appLocalized("导入素材"))
                .accessibilityIdentifier("editor.library.import")
                .transition(.opacity)
            }
            Button(action: onCollapse) {
                EditorToolbarIconSurface(systemName: "sidebar.left")
            }
            .buttonStyle(.editorToolbarPress)
            .help(appLocalized("收起（⌥⌘L）"))
            .accessibilityLabel(appLocalized("收起素材面板"))
        }
        .animation(reduceMotion ? nil : SpringMotion.fade, value: page == .media)
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: 48)
        .background { Color.clear.contentShape(Rectangle()).onTapGesture { editorStore.clearWorkspaceSelection() } }
    }

    private func importDrop(_ providers: [NSItemProvider], destination: UUID?) -> Bool {
        return EditorMediaDrag.readAll(providers,
            onFailure: { editorStore.reportError?(appLocalized("无法读取拖入的素材，请重新拖入。")) }) { items in
            let urls = items.compactMap { item -> URL? in
                if case let .file(url) = item { return url }
                return nil
            }
            importIntoBin(urls, destination: destination)
        }
    }

    private func importIntoBin(_ urls: [URL], destination: UUID?) {
        let assets = editorStore.importMediaAssets(urls, into: destination)
        editorStore.libraryPage = .media
        if let asset = assets.first {
            UserDefaults.standard.set("project", forKey: "editor.mediaLibrary.scope")
            if let filter = UserDefaults.standard.string(forKey: "editor.mediaLibrary.filter"),
               !filter.isEmpty, filter != asset.kind.rawValue {
                UserDefaults.standard.set("", forKey: "editor.mediaLibrary.filter")
            }
            editorStore.mediaRevealID = asset.id
        }
    }

    private func importFiles() {
        if UserDefaults.standard.string(forKey: "editor.mediaLibrary.filter") == "recording" {
            EditorMenuBridge.shared.importRecordingRequest.send()
            return
        }
        let destination = openFolderID
        EditorImportFilePicker.choose(
            directory: ProjectFiles.package?.deletingLastPathComponent() ?? ProjectStore.savedProjectsFolder,
            extensions: EditorMediaLibrary.extensions
        ) { urls in
            importIntoBin(urls, destination: destination)
        }
    }
}

/// The media bin: grid or list, adjustable tile size, live previews
/// (Rive plays and video skims under the pointer, audio shows its waveform
/// and can be auditioned), click to select, Delete to remove.
struct EditorMediaLibrary: View, Equatable {
    enum Scope: String { case project, library }

    /// Not observed: the bin redraws only when its own assets change (see
    /// `==`), never on every frame of a timeline or canvas drag.
    let editorStore: EditorStore
    let projectAssets: [MediaAsset]
    let projectFolders: MediaFolderIndex
    @Binding var openFolderID: UUID?
    @Binding var searching: Bool
    let recordingSources: [RecordingSource]
    let mediaRevealID: UUID?
    var isActive = true
    let importDrop: ([NSItemProvider], UUID?) -> Bool
    let onImport: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.editorStore === rhs.editorStore
            && lhs.projectAssets == rhs.projectAssets && lhs.recordingSources == rhs.recordingSources
            && lhs.mediaRevealID == rhs.mediaRevealID
            && lhs.projectFolders == rhs.projectFolders
            && lhs.isActive == rhs.isActive
    }
    @AppStorage("editor.mediaLibrary.filter") private var filterRaw = ""
    @AppStorage("editor.mediaLibrary.scope") private var scopeRaw = Scope.project.rawValue
    @AppStorage("editor.mediaLibrary.list") private var showsList = false
    @AppStorage("editor.mediaLibrary.tileWidth") private var tileWidth = 120.0
    /// Measured width of the grid, so the tiles can shrink with the panel.
    @State private var gridWidth: CGFloat = 0
    @State private var filterViewportWidth: CGFloat = 0
    /// Narrower than this a card has no room for a legible name.
    private static let minimumTileWidth: CGFloat = 64
    @State private var backTarget = false
    @State private var folderMotion = InspectorMotion()
    @State private var editingFolderID: UUID?
    @State private var editingSourceID: UUID?
    private var mediaSelection: EditorMediaSelection { editorStore.mediaSelection }
    private var selection: Set<UUID> {
        get { mediaSelection.ids }
        nonmutating set { mediaSelection.ids = newValue }
    }
    @State private var query = ""
    @State private var presentationCache = EditorMediaPresentationCache()
    /// Geometry collected for marquee hit-testing only. Kept in a non-observed
    /// reference box so ScrollView frame preference updates never rebuild the
    /// entire library view hierarchy on every scroll frame.
    @State private var geometryBox = EditorMediaGeometryBox()
    @State private var marquee = EditorMediaMarquee()
    @State private var tapTracker = EditorMediaTapTracker()
    @FocusState private var focused: Bool
    @FocusState private var searchFocused: Bool
    @ObservedObject private var audition = MediaAudition.shared
    @ObservedObject private var library = AssetLibrary.shared
    /// Written, never read for drawing: the monitor's own overlay observes it.
    private let monitor = EditorAssetMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct ResultsMode: Equatable {
        let scope: Scope
        let filter: String
        let list: Bool
        let folder: UUID?
    }
    @Namespace private var selectionSpace

    @Namespace private var categorySelection
    private var folderIndex: MediaFolderIndex {
        scope == .project ? projectFolders : library.favoriteFolders
    }
    private var currentFolder: MediaFolderIndex.Folder? { folderIndex.folder(openFolderID) }
    private var folderView: MediaFolderView {
        MediaFolderView(index: folderIndex, current: currentFolder, filter: filterRaw, query: searchText)
    }
    private var resultsMode: ResultsMode {
        .init(scope: scope, filter: filterRaw, list: showsList, folder: currentFolder?.id)
    }
    private var emptyProject: Bool { scope == .project && allAssets.isEmpty && recordingSources.isEmpty && projectFolders.folders.isEmpty }
    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var scope: Scope { Scope(rawValue: scopeRaw) ?? .project }
    private var allAssets: [MediaAsset] { projectAssets }

    /// Library entries shown with the same tiles as project assets.
    private var recordings: [RecordingSource] {
        guard scope == .project, filterRaw.isEmpty || filterRaw == "recording" else { return [] }
        let text = searchText
        let view = folderView
        return recordingSources.filter {
            view.includes($0.id) && (text.isEmpty ||
                RecordingSourcePresentation.name($0).localizedCaseInsensitiveContains(text))
        }
    }

    private var assets: [MediaAsset] {
        let view = folderView
        let result = presentationCache.assets(project: projectAssets, library: library.entries,
            scope: scope.rawValue, filter: filterRaw, query: query)
        return view.index.folders.isEmpty ? result : result.filter { view.includes($0.id) }
    }

    private var visibleRevealID: UUID? {
        guard isActive, scope == .project, let id = mediaRevealID else { return nil }
        return recordings.contains { $0.id == id } || assets.contains { $0.id == id } ? id : nil
    }

    static let audioExtensions = ["mp3", "m4a", "wav", "aiff", "aif", "aac", "caf", "flac"]
    static let extensions = ["mov", "mp4", "m4v", "png", "jpg", "jpeg", "heic", "gif", "webp", "tiff",
                             "html", "dmhtml", "dogscproject"] + audioExtensions

    private enum ScrollTarget { case top }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                if searching {
                    searchField.transition(.editorSwap(edge: .top))
                }
                HStack(spacing: 6) {
                    scopeBar
                    Button { createFolder(items: []) } label: {
                        AppLineIcon(kind: .folderAdd, size: 16)
                            .foregroundStyle(EditorTheme.secondaryText)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7))
                    .help(appLocalized("新建文件夹"))
                    .accessibilityLabel(appLocalized("新建文件夹"))
                }
                mediaTypeFilters
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, currentFolder == nil ? 10 : 9)
            .onChange(of: searching) { _, enabled in
                if !enabled { query = "" }
            }
            .background { Color.clear.contentShape(Rectangle()).onTapGesture { editorStore.clearWorkspaceSelection() } }

            VStack(spacing: 0) {
                if let folder = currentFolder {
                    folderHeader(folder)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .background { Color.clear.contentShape(Rectangle()).onTapGesture { editorStore.clearWorkspaceSelection() } }
                }
                GeometryReader { viewport in
                    results(height: viewport.size.height)
                        .modifier(MediaFolderResultFeedback(motion: folderMotion))
                }
            }
            .modifier(MediaFolderBackGesture(
                folderID: isActive && editingFolderID == nil && editingSourceID == nil ? currentFolder?.id : nil,
                motion: folderMotion, back: leaveFolder
            ))
        }
    }

    private func results(height: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                content(minimumHeight: max(height - 12, 0))
                    .padding(.bottom, 12)
                    .id(ScrollTarget.top)
            }
                .scrollIndicators(.never)
                .onChange(of: editingFolderID) { _, id in
                    guard let id, currentFolder == nil else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
                .onChange(of: editingSourceID) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: resultsMode) { previous, next in
                    guard mediaRevealID == nil,
                          previous.scope != next.scope || previous.filter != next.filter || previous.folder != next.folder else { return }
                    proxy.scrollTo(ScrollTarget.top, anchor: .top)
                }
                .onChange(of: searchText) { _, _ in
                    if mediaRevealID == nil { proxy.scrollTo(ScrollTarget.top, anchor: .top) }
                }
                .onChange(of: mediaRevealID, initial: true) { _, id in
                    guard let id else { return }
                    query = ""
                    openFolderID = projectFolders.location(of: id)
                }
                .onChange(of: currentFolder?.id) { _, id in
                    if id == nil, mediaRevealID == nil { openFolderID = nil }
                    if editorStore.mediaRevealID == nil { clearMediaSelection() }
                }
                .onChange(of: folderIndex) { _, _ in
                    if folderIndex.folder(editingFolderID) == nil { editingFolderID = nil }
                    let visible = Set(recordings.map(\.id) + assets.map(\.id))
                    selection.formIntersection(visible)
                    marquee.end()
                }
                .task(id: visibleRevealID) {
                    guard let id = visibleRevealID else { return }
                    await Task.yield()
                    guard !Task.isCancelled, editorStore.mediaRevealID == id else { return }
                    selection = [id]
                    focused = true
                    monitor.returnToProgramme()
                    withAnimation(SpringMotion.standard) { proxy.scrollTo(id, anchor: .center) }
                    editorStore.mediaRevealID = nil
                }
                .onChange(of: scopeRaw) { _, _ in
                    openFolderID = mediaRevealID.flatMap { projectFolders.location(of: $0) }
                    if editorStore.mediaRevealID == nil { clearMediaSelection() }
                    if scope == .library, filterRaw == "recording" { filterRaw = "" }
                }
                .onChange(of: filterRaw) { _, _ in
                    guard editorStore.mediaRevealID == nil else { return }
                    let visible = Set(recordings.map(\.id) + assets.map(\.id))
                    if !selection.isSubset(of: visible) { clearMediaSelection() }
                }
        }
    }

    private func content(minimumHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if emptyProject {
                emptyImport.contextMenu { blankAreaMenu }
            } else {
                // Move one live results surface. No retiring grid, duplicate
                // thumbnail tasks or per-item animations during filter changes.
                VStack(alignment: .leading, spacing: 0) {
                    mediaItems
                    if scope == .project, filterRaw.isEmpty, !searching, !showsList,
                       !recordings.isEmpty || !assets.isEmpty {
                        importMore
                    }
                }
                    .keyframeAnimator(initialValue: 1.0, trigger: resultsMode) { grid, phase in
                        grid.opacity(0.32 + 0.68 * phase).offset(y: 7 * (1 - phase))
                    } keyframes: { _ in
                        MoveKeyframe(reduceMotion ? 1.0 : 0.0)
                        CubicKeyframe(1.0, duration: 0.19)
                    }
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: EditorMediaContentTop.self,
                            value: geometry.frame(in: .named(selectionSpace)).minY)
                    })
            }
        }
        // Padding belongs to the drag surface, never to a card's hit area.
        .padding(.horizontal, MediaBinSpacing.edge)
        .padding(.top, 4)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .topLeading)
        .background {
            Color.clear.contentShape(Rectangle())
                .gesture(marqueeGesture)
                .contextMenu { EditorDeferredMenuContent { blankAreaMenu } }
                .simultaneousGesture(SpatialTapGesture(count: 2, coordinateSpace: .named(selectionSpace)).onEnded { tap in
                    if tap.location.y >= geometryBox.contentTop { onImport() }
                })
        }
        .overlay(alignment: .topLeading) { EditorMediaMarqueeOverlay(marquee: marquee) }
        .clipped()
        .coordinateSpace(name: selectionSpace)
        .onPreferenceChange(EditorMediaItemFrames.self) { geometryBox.itemFrames = $0 }
        .onPreferenceChange(EditorMediaContentTop.self) { geometryBox.contentTop = $0 }
        .focusable(isActive)
        .focusEffectDisabled()
        .focused($focused)
        .onDeleteCommand {
            guard isActive, editingFolderID == nil, editingSourceID == nil else { return }
            deleteSelection()
        }
        // A full keyboard's forward delete reads as "remove" too.
        .onKeyPress(.deleteForward) {
            guard isActive, editingFolderID == nil, editingSourceID == nil else { return .ignored }
            deleteSelection()
            return .handled
        }
        .onKeyPress(.return) {
            guard isActive, editingFolderID == nil, editingSourceID == nil else { return .ignored }
            if selection.count == 1, let id = selection.first, recordings.contains(where: { $0.id == id }) {
                insertRecording(id); return .handled
            }
            guard selection.count == 1, let asset = assets.first(where: { selection.contains($0.id) }) else { return .ignored }
            place(asset)
            return .handled
        }
        .onKeyPress(.escape) {
            guard isActive else { return .ignored }
            if editingSourceID != nil { editingSourceID = nil }
            else if editingFolderID != nil { editingFolderID = nil }
            else if selection.isEmpty, currentFolder != nil { leaveFolder() }
            else { clearMediaSelection() }
            return .handled
        }
        // I and O mark the preview, as everywhere else in editing. Only while
        // the bin itself holds the keyboard, so they stay typable in search.
        .onKeyPress("i") {
            guard isActive, focused, monitor.isPreviewing else { return .ignored }
            monitor.playback.markInHere(); return .handled
        }
        .onKeyPress("o") {
            guard isActive, focused, monitor.isPreviewing else { return .ignored }
            monitor.playback.markOutHere(); return .handled
        }
        .onChange(of: focused) { _, value in editorStore.mediaLibraryHasKeyboardFocus = value }
        .onChange(of: selection.isEmpty) { _, empty in
            if empty {
                tapTracker.reset()
                if !editorStore.mediaLibraryHasKeyboardFocus { focused = false }
            }
        }
        .onChange(of: isActive) { _, value in
            if !value {
                searchFocused = false
                focused = false
                editorStore.mediaLibraryHasKeyboardFocus = false
                marquee.end()
                audition.stop()
                monitor.returnToProgramme()
            }
        }
        .onDisappear { editorStore.mediaLibraryHasKeyboardFocus = false; marquee.end(); monitor.returnToProgramme() }
        .onAppear { library.reloadInBackground() }
    }

    @ViewBuilder private var mediaItems: some View {
        let folders = folderView.visibleFolders
        if !folders.isEmpty {
            folderRows(folders).padding(.bottom, MediaBinSpacing.rows)
        }
        if assets.isEmpty && recordings.isEmpty {
            if folders.isEmpty { emptyResult.allowsHitTesting(false) }
        } else if showsList {
            LazyVStack(spacing: MediaBinSpacing.list) {
                recordingCards
                ForEach(assets) { row($0).background(itemFrame($0.id)) }
            }
        } else {
            // The thumbnail size is a preference, not a promise: a panel
            // dragged narrower than one tile has to shrink its tiles, or the
            // grid keeps laying out 120pt cards in an 80pt column and clips
            // them, squeezing each name into a vertical strip of characters.
            let columnMinimum = gridWidth > 0
                ? min(tileWidth, max(gridWidth - 2, Self.minimumTileWidth))
                : tileWidth
            LazyVGrid(columns: [GridItem(.adaptive(minimum: columnMinimum,
                                                  maximum: max(columnMinimum, tileWidth * 1.6)),
                                         spacing: MediaBinSpacing.columns)], spacing: MediaBinSpacing.rows) {
                recordingCards
                ForEach(assets) { tile($0).background(itemFrame($0.id)) }
                if scope == .project, filterRaw == "recording" { addRecordingCard }
            }
            .background(GeometryReader { geometry in
                Color.clear.preference(key: EditorMediaGridWidthKey.self, value: geometry.size.width)
            })
            .onPreferenceChange(EditorMediaGridWidthKey.self) { width in
                guard abs(width - gridWidth) > 0.5 else { return }
                gridWidth = width
            }
        }
    }

    private func itemFrame(_ id: UUID) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: EditorMediaItemFrames.self,
                value: [id: geometry.frame(in: .named(selectionSpace))])
        }
    }

    private func clearMediaSelection() {
        selection.removeAll(); editorStore.mediaRevealID = nil; marquee.end()
        monitor.returnToProgramme()
    }

    private var marqueeGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(selectionSpace))
            .onChanged { drag in
                let frames = geometryBox.itemFrames
                guard isActive, marquee.isActive || !frames.values.contains(where: { $0.contains(drag.startLocation) }) else { return }
                guard marquee.isActive || hypot(drag.translation.width, drag.translation.height) > 3 else { return }
                if !marquee.isActive {
                    let flags = NSEvent.modifierFlags
                    monitor.returnToProgramme()
                    marquee.begin(at: drag.startLocation,
                        base: flags.contains(.shift) || flags.contains(.command) ? selection : [], frames: frames)
                    editorStore.mediaRevealID = nil
                    focused = true
                }
                let selected = marquee.update(to: drag.location)
                if selection != selected { selection = selected }
            }
            .onEnded { drag in
                defer { marquee.end() }
                guard isActive else { return }
                if !marquee.isActive, !geometryBox.itemFrames.values.contains(where: { $0.contains(drag.startLocation) }) {
                    editorStore.clearWorkspaceSelection()
                    focused = false
                }
            }
    }

    private var recordingCards: some View {
        let durations = editorStore.recordingDurations()
        return ForEach(recordings) { source in
            RecordingSourceLibraryCard(source: source,
                name: RecordingSourcePresentation.name(source),
                color: RecordingSourcePresentation.color(source.id, among: recordingSources),
                knownDuration: durations[source.id],
                selected: selection.contains(source.id),
                isFocused: editorStore.mediaLibraryHasKeyboardFocus,
                select: {
                    if isPlacementTap(source.id) {
                        insertRecording(source.id)
                    } else {
                        selectMedia(source.id)
                        if selection == [source.id] { previewRecording(source) } else { monitor.returnToProgramme() }
                    }
                },
                favorite: library.isFavorite(RecordingSourcePresentation.url(source)?.path ?? ""),
                toggleFavorite: { toggleRecordingFavorite(source) },
                actionWidth: tileWidth - 8,
                showsList: showsList,
                isRenaming: editingSourceID == source.id,
                finishRename: { name in
                    guard editingSourceID == source.id else { return }
                    editingSourceID = nil
                    editorStore.renameRecordingSource(source.id, to: name)
                },
                insert: { insertRecording(source.id) })
                .contextMenu { EditorDeferredMenuContent { recordingMenu(source) } }
                .id(source.id)
                .background(itemFrame(source.id))
        }
    }

    @ViewBuilder
    private func recordingMenu(_ source: RecordingSource) -> some View {
        let targets = mediaSelection.targets(for: source.id)
        organizeMenu(targets)
        Divider()
        Button(appLocalized("插入到主轨")) { insertRecording(source.id) }
        Button(appLocalized(library.isFavorite(RecordingSourcePresentation.url(source)?.path ?? "") ? "取消收藏" : "收藏")) {
            toggleRecordingFavorite(source)
        }
        if source.id != RecordingSource.primaryID {
            Button(appLocalized("重命名录制")) { editingSourceID = source.id }
        }
        if source.id != RecordingSource.primaryID || targets.count > 1 {
            Divider()
            Button(appLocalized(targets.count > 1 ? "移除所选素材" : "从项目移除"), role: .destructive) {
                removeSelection(targets)
            }
        }
    }
    private var addRecordingCard: some View {
        Button { EditorMenuBridge.shared.importRecordingRequest.send() } label: {
            VStack(alignment: .leading, spacing: 4) {
                Rectangle().fill(.clear)
                    .aspectRatio(1.6, contentMode: .fit)
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(RecordingDesign.fill2, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
                    .overlay { AppLineIcon(kind: .plus, size: 20) }
                Text(appLocalized("导入录屏项目")).font(.appUI(size: 12))
            }.foregroundStyle(RecordingDesign.tertiary).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    /// Six chips that refuse to compress used to set the panel's minimum
    /// width: dragging the sidebar narrower than their sum pushed the whole
    /// column — tabs, search and the grid with it — past the panel's edge and
    /// it was simply clipped. They scroll instead, so every filter stays
    /// reachable at any width and nothing else is pulled out of view.
    private var mediaTypeFilters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                mediaTypeChip("", "全部")
                if scope == .project { mediaTypeChip("recording", "录制").transition(.opacity) }
                mediaTypeChip("video", "视频")
                mediaTypeChip("image", "图片")
                mediaTypeChip("audio", "音频")
                mediaTypeChip("animation", "动效")
            }
            .frame(minWidth: filterViewportWidth, alignment: .leading)
            .background { Color.clear.contentShape(Rectangle()).onTapGesture { editorStore.clearWorkspaceSelection() } }
            .animation(reduceMotion ? nil : AppPageMotion.animation, value: scope)
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: filterRaw)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { filterViewportWidth = $0 }
    }
    private func mediaTypeChip(_ raw: String, _ title: String) -> some View {
        LibraryFilterChip(title: appLocalized(title), selected: filterRaw == raw,
                          selection: categorySelection) {
            if filterRaw != raw { filterRaw = raw }
        }
    }

    // MARK: Header

    /// 本项目 / 素材库: a quiet two-way switch.
    private var scopeBar: some View {
        HStack(spacing: 2) {
            scopeButton(.project, "本项目", count: allAssets.count + recordingSources.count)
            scopeButton(.library, "素材库", count: library.entries.count(where: \.favorite))
        }
        .appSelectionIndicator(scope) {
            EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control + 2, style: .continuous).fill(EditorTheme.inset))
    }

    private func scopeButton(_ value: Scope, _ title: String, count: Int) -> some View {
        LibraryScopeButton(
            title: appLocalized(title),
            count: count,
            selected: scope == value
        ) {
            guard value != scope else { return }
            if value == .library, filterRaw == "recording" { filterRaw = "" }
            scopeRaw = value.rawValue
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            AppLineIcon(kind: .search, size: 12).foregroundStyle(EditorTheme.tertiaryText)
            TextField(appLocalized("搜索素材"), text: Binding(get: { query }, set: { query = $0; clearMediaSelection() })).textFieldStyle(.plain).font(.appUI(size: 13))
                .focused($searchFocused)
                .onAppear { searchFocused = true }
                .onExitCommand {
                    if !query.isEmpty { query = ""; clearMediaSelection() }
                    else { withAnimation(SpringMotion.wash) { searching = false } }
                }
            if !filterRaw.isEmpty || !searchText.isEmpty || currentFolder != nil {
                Text("\(assets.count + recordings.count)")
                    .font(.appUI(size: 11).monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize()
            }
            if scope == .library {
                Button { NSWorkspace.shared.activateFileViewerSelecting([library.folder]) } label: {
                    AppLineIcon(kind: .folder, size: 13).frame(width: 24, height: 24)
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
                .foregroundStyle(EditorTheme.secondaryText)
                .help(appLocalized("在访达中打开素材库文件夹"))
            }
            if !query.isEmpty {
                Button { query = ""; clearMediaSelection() } label: {
                    EditorSymbol("xmark.circle.fill", size: 10).font(.system(size: 10)).foregroundStyle(EditorTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous).fill(EditorTheme.controlWell))
    }

    private var emptyResult: some View {
        let message: String = if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            "没有找到相关素材"
        } else if currentFolder != nil && filterRaw.isEmpty {
            "文件夹为空，可从素材右键菜单移入"
        } else if scope == .library && !library.entries.contains(where: \.favorite) {
            "点素材上的星标收藏，所有项目都能在这里找到它"
        } else {
            "这一类还没有素材"
        }
        return Text(appLocalized(message))
            .font(.appUI(size: 13))
            .foregroundStyle(EditorTheme.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .padding(.horizontal, 12)
    }

    private var importMore: some View {
        VStack(spacing: 10) {
            Button(action: onImport) {
                HStack(spacing: 7) {
                    AppLineIcon(kind: .download, size: 15)
                    Text(appLocalized("导入本地素材"))
                        .font(.appUI(size: 12.5, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.84)
                }
                .frame(maxWidth: .infinity, minHeight: 35)
                .contentShape(Rectangle())
            }
            .buttonStyle(EditorQuietButtonStyle())
            Text(appLocalized("双击插入，或拖到时间线"))
                .font(.appUI(size: 11))
                .foregroundStyle(EditorTheme.secondaryText)
                .multilineTextAlignment(.center)
                .allowsHitTesting(false)
        }
        .padding(.top, MediaBinSpacing.rows)
    }

    private var emptyImport: some View {
        Button(action: onImport) {
            VStack(spacing: 10) {
                AppLineIcon(kind: .download, size: 22)
                    .foregroundStyle(EditorTheme.secondaryText)
                Text(appLocalized("导入素材"))
                    .font(.appUI(size: 14, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                Text(appLocalized("点击选择，或把视频、图片、音频、HTML 动效拖到这里"))
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .multilineTextAlignment(.center)
                Text(appLocalized("只记录原文件位置，不复制"))
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.tertiaryText)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 200)
            .background(
                RoundedRectangle(cornerRadius: EditorInterfaceRadius.group, style: .continuous)
                    .fill(EditorTheme.cardFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Folder navigation and organization

    private func navigate(to id: UUID?) {
        query = ""
        filterRaw = ""
        showFolder(id)
    }

    private func leaveFolder() {
        // Returning only widens the current search or category to the root.
        showFolder(nil)
    }

    private func showFolder(_ id: UUID?) {
        clearMediaSelection()
        audition.stop()
        openFolderID = id
        focused = true
    }

    private func folderHeader(_ folder: MediaFolderIndex.Folder) -> some View {
        HStack(spacing: 6) {
            Button(action: leaveFolder) {
                MediaFolderBackIndicator(motion: folderMotion)
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 6))
            .help(appLocalized("返回上一级"))
            .accessibilityLabel(appLocalized("返回上一级"))
            .onDrop(of: [EditorMediaDrag.mediaType, EditorMediaDrag.recordingType], isTargeted: $backTarget) {
                receive($0, destination: nil)
            }
            HStack(spacing: 6) {
                AppLineIcon(kind: .folder, size: 16).foregroundStyle(EditorTheme.accent)
                if editingFolderID == folder.id {
                    FolderNameField(folder: folder) { finishRename(folder, name: $0) }
                } else {
                    Text(folder.name).lineLimit(1).truncationMode(.middle)
                        .font(.appUI(size: 13, weight: .semibold))
                }
                Spacer(minLength: 0)
            }
            .overlay {
                if editingFolderID == nil {
                    InspectorDragSpace(motion: folderMotion)
                        .onTapGesture { editorStore.clearWorkspaceSelection() }
                }
            }
            Menu { folderMenu(folder) } label: {
                AppLineIcon(kind: .ellipsis, size: 16).frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(appLocalized("文件夹选项"))
        }
        .foregroundStyle(EditorTheme.primaryText)
        .background(RoundedRectangle(cornerRadius: 6).fill(backTarget ? EditorTheme.selectionWash : .clear))
        .transition(.opacity)
    }

    private func folderRows(_ folders: [MediaFolderIndex.Folder]) -> some View {
        let columns = showsList ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 142), spacing: 12)]
        let counts = folderIndex.counts
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(folders) { folder in
                MediaFolderTile(folder: folder, count: counts[folder.id, default: 0],
                                acceptsFiles: scope == .project,
                                editingFolderID: $editingFolderID,
                                finishRename: { finishRename(folder, name: $0) },
                                open: { navigate(to: folder.id) },
                                drop: { receive($0, destination: folder.id) })
                    .contextMenu { EditorDeferredMenuContent { folderMenu(folder) } }
                    .id(folder.id)
            }
        }
    }

    @ViewBuilder private var blankAreaMenu: some View {
        Button(appLocalized("新建文件夹")) { createFolder(items: []) }
        if !selection.isEmpty { organizeMenu(selection) }
        if let currentFolder {
            Divider()
            Button(appLocalized("返回上一级"), action: leaveFolder)
            folderMenu(currentFolder)
        }
    }

    @ViewBuilder private func folderMenu(_ folder: MediaFolderIndex.Folder) -> some View {
        if currentFolder == nil {
            Button(appLocalized("打开文件夹")) { navigate(to: folder.id) }
            if !selection.isEmpty {
                Button(appLocalized("将所选素材移到这里")) { move(selection, to: folder.id) }
            }
        }
        Button(appLocalized("重命名文件夹")) { editingFolderID = folder.id }
        Divider()
        Button(appLocalized("解散文件夹并保留素材")) {
            if editFolders("解散文件夹", { $0.dissolve(folder.id) }) { navigate(to: nil) }
        }
    }

    @ViewBuilder private func organizeMenu(_ ids: Set<UUID>) -> some View {
        let index = folderIndex
        Button(String(format: appLocalized("用所选 %lld 项新建文件夹"), Int64(ids.count))) {
            createFolder(items: ids)
        }
        if !index.folders.isEmpty {
            Menu(appLocalized("移到文件夹")) {
                ForEach(index.folders) { folder in
                    Button(folder.name) { move(ids, to: folder.id) }
                        .disabled(ids.allSatisfy { index.location(of: $0) == folder.id })
                }
            }
            if ids.contains(where: { index.location(of: $0) != nil }) {
                Button(appLocalized("移出文件夹")) { move(ids, to: nil) }
            }
        }
    }

    private func createFolder(items: Set<UUID>) {
        var id: UUID?
        guard editFolders("新建文件夹", { index in
            id = index.create(appLocalized("未命名文件夹"), items: items, atStart: true)
        }), let id else { return }
        navigate(to: nil)
        editingFolderID = id
    }

    private func finishRename(_ folder: MediaFolderIndex.Folder, name: String?) {
        guard editingFolderID == folder.id else { return }
        editingFolderID = nil
        guard let name, folderIndex.folder(folder.id) != nil,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name != folder.name else { return }
        _ = editFolders("重命名文件夹") { $0.rename(folder.id, to: name) }
    }

    private func editFolders(_ action: String, _ change: (inout MediaFolderIndex) -> Void) -> Bool {
        guard isActive else { return false }
        do {
            switch scope {
            case .project:
                var timeline = editorStore.project.timeline
                change(&timeline.mediaFolders)
                timeline.mediaFolders.retain(Set(timeline.mediaAssets.map(\.id) + editorStore.project.sources.map(\.id)))
                try editorStore.replaceTimeline(with: timeline, actionName: action)
            case .library:
                var index = library.mediaFolders
                change(&index)
                index.retain(Set(library.entries.filter(\.favorite).map(\.id)))
                try library.setMediaFolders(index)
            }
            return true
        } catch {
            editorStore.reportError?(appErrorDescription(error))
            return false
        }
    }

    private func move(_ ids: Set<UUID>, to destination: UUID?) {
        guard !ids.isEmpty, editFolders("移动素材", { $0.move(ids, to: destination) }) else { return }
        clearMediaSelection()
        focused = true
    }

    /// Use the card's ordinary drag payload so drops on canvas and timeline
    /// still place a single asset. Only a folder consumes the bin selection.
    private func receive(_ providers: [NSItemProvider], destination: UUID?) -> Bool {
        guard isActive else { return false }
        if scope == .project, providers.contains(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) {
            return importDrop(providers, destination)
        }
        defer { EditorMediaDrag.endLocalDrag() }
        let origin = scope
        let selected = selection
        return EditorMediaDrag.read(providers) { item in
            guard origin == scope, isActive else { return }
            let id: UUID
            switch (origin, item) {
            case (.project, .asset(let value)), (.project, .recording(let value)): id = value
            case (.library, .library(let path)):
                guard let entry = library.entries.first(where: { $0.path == path && $0.favorite }) else { return }
                id = entry.id
            default: return
            }
            move(selected.contains(id) ? selected : [id], to: destination)
        }
    }

    // MARK: Items

    /// Absolute path of a tile (library entries are already absolute).
    private func absolutePath(_ asset: MediaAsset) -> String {
        scope == .library ? asset.path : ProjectFiles.resolve(asset.path)
    }

    private func isMissing(_ asset: MediaAsset) -> Bool { EditorMediaPresence.shared.isMissing(absolutePath(asset)) }

    private func libraryEntry(_ asset: MediaAsset) -> AssetLibrary.Entry? {
        scope == .library ? library.entries.first { $0.id == asset.id } : nil
    }

    /// Registers a library item in this project's bin and places
    /// it. Placing is a timeline edit, so the monitor goes back to the
    /// programme to show what just landed there — unless the viewer is
    /// pulling marked spans out of the file in the monitor, where the marks
    /// and the position have to survive the add so the next span is one
    /// gesture away. What the marks enclose is all that is placed.
    private func place(_ asset: MediaAsset) {
        let range = monitor.sourceRange(forPath: absolutePath(asset))
        if range == nil { monitor.returnToProgramme() }
        let target: MediaAsset? = scope == .library
            ? editorStore.importMediaAssets([URL(fileURLWithPath: asset.path)]).first
            : asset
        guard let target else { return }
        editorStore.placeMediaAsset(target, sourceRange: range)
    }

    /// A recording goes into the main track the same way: as itself, or as
    /// the span the monitor marked.
    private func insertRecording(_ id: UUID) {
        let range = recordings.first { $0.id == id }
            .flatMap { RecordingSourcePresentation.url($0) }
            .flatMap { monitor.sourceRange(forPath: $0.path) }
        if range == nil { monitor.returnToProgramme() }
        editorStore.insertRecording(id, sourceRange: range)
    }

    /// Favouriting copies the file into the library; a failed copy must not
    /// leave a favourite pointing at a file the library does not have.
    private func toggleFavorite(_ asset: MediaAsset) {
        do { try library.toggleFavorite(path: absolutePath(asset), kind: asset.kind, name: asset.name) }
        catch { editorStore.reportError?(appErrorDescription(error)) }
    }

    /// A recording is favourited by its screen file, so the library keeps it
    /// even after this project goes.
    private func toggleRecordingFavorite(_ source: RecordingSource) {
        guard let url = RecordingSourcePresentation.url(source) else { return }
        let name = RecordingSourcePresentation.name(source)
        do { try library.toggleFavorite(path: url.path, kind: .video, name: name) }
        catch { editorStore.reportError?(appErrorDescription(error)) }
    }

    private func dragPayload(_ asset: MediaAsset) -> NSItemProvider {
        EditorMediaDrag.provider(for: scope == .library ? .library(asset.path) : .asset(asset.id))
    }

    /// Single click selects and previews immediately (zero double-click timeout
    /// delay); a rapid second click on the same tile places it.
    private func isPlacementTap(_ id: UUID) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let unmodified = flags.intersection([.command, .shift, .control]).isEmpty
        if !selection.contains(id) || !unmodified { tapTracker.reset() }
        return unmodified && tapTracker.registerTap(id: id)
    }

    private func handleMediaTap(_ asset: MediaAsset, missing: Bool) {
        if isPlacementTap(asset.id) {
            if !missing { place(asset) }
        } else {
            tap(asset)
        }
    }

    private func tap(_ asset: MediaAsset) {
        selectMedia(asset.id)
        if selection == [asset.id], !isMissing(asset) { monitor.preview(asset, at: absolutePath(asset)) }
        else { monitor.returnToProgramme() }
    }

    private func previewRecording(_ source: RecordingSource) {
        monitor.previewRecording(source, name: RecordingSourcePresentation.name(source),
            audio: editorStore.project.audio, camera: editorStore.project.camera)
    }

    private func selectMedia(_ id: UUID) {
        focused = true
        editorStore.mediaLibraryHasKeyboardFocus = true
        editorStore.mediaRevealID = nil
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if NSApp.currentEvent?.type == .rightMouseDown || NSApp.currentEvent?.type == .rightMouseUp || flags.contains(.control) {
            if !selection.contains(id) { selection = [id] }
        } else {
            mediaSelection.select(id, in: recordings.map(\.id) + assets.map(\.id), modifiers: flags)
        }
    }

    private func tile(_ asset: MediaAsset) -> some View {
        let missing = isMissing(asset)
        let selected = selection.contains(asset.id)
        let favorite = library.isFavorite(absolutePath(asset))
        return EditorHoverStateContainer(animated: true) { hovered in
            VStack(alignment: .leading, spacing: 4) {
                EditorMediaThumbnail(selected: selected, isFocused: editorStore.mediaLibraryHasKeyboardFocus) {
                    ZStack {
                        MediaPreview(asset: asset,
                                     isHovered: isActive && hovered && !missing)
                            .frame(maxWidth: .infinity)
                            .opacity(missing ? 0.35 : 1)
                        if missing {
                            if scope == .project {
                                Button(appLocalized("重新关联")) { relink(asset) }
                                    .font(.appUI(size: 12, weight: .semibold))
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 10).frame(height: 24)
                                    .background(Capsule().fill(EditorTheme.focus))
                                    .foregroundStyle(EditorTheme.onAccentFill)
                            } else {
                                Text(appLocalized("文件缺失")).font(.appUI(size: 12, weight: .semibold)).foregroundStyle(EditorTheme.bodyText)
                            }
                        }
                        VStack {
                            // One cluster in the corner the pointer reaches for,
                            // trimmed to what the tile's width can hold.
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                EditorMediaCardActions(
                                    items: cardActions(asset, missing: missing, hovered: hovered, favorite: favorite),
                                    available: tileWidth - 8)
                            }
                            Spacer(minLength: 0)
                            HStack {
                                Spacer(minLength: 0)
                                if !missing, asset.kind == .video || asset.kind == .audio {
                                    MediaDurationBadge(path: absolutePath(asset))
                                }
                            }
                        }
                        .padding(4)
                    }
                }
                HStack(spacing: 2) {
                    Text(asset.displayName)
                        .font(.appUI(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(missing ? EditorTheme.secondaryText : EditorTheme.bodyText)
                        .help(asset.name)
                    if !missing {
                        MediaInsertButton { place(asset) }
                    }
                }
                .frame(minHeight: 20)
            }
            .contentShape(Rectangle())
        }
        // Single tap fires immediately (no double-click timeout wait) while
        // still letting inner card buttons (+, ★) win over the card tap.
        .onTapGesture { handleMediaTap(asset, missing: missing) }
        .onDrag { dragPayload(asset) }
        .contextMenu { EditorDeferredMenuContent { menu(asset, missing: missing) } }
    }

    private func row(_ asset: MediaAsset) -> some View {
        let missing = isMissing(asset)
        let selected = selection.contains(asset.id)
        let favorite = library.isFavorite(absolutePath(asset))
        return EditorHoverStateContainer(animated: false) { hovered in
            HStack(spacing: 8) {
                MediaPreview(asset: asset, isHovered: isActive && hovered && !missing)
                    .frame(width: 52, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .opacity(missing ? 0.35 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if favorite { EditorSymbol("star.fill", size: 8).font(.system(size: 8)).foregroundStyle(EditorTheme.focus) }
                        Text(asset.displayName)
                            .font(.appUI(size: 13, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(EditorTheme.primaryText)
                            .help(asset.name)
                    }
                    HStack(spacing: 4) {
                        Text(missing ? appLocalized("文件缺失") : kindName(asset.kind))
                            .foregroundStyle(missing ? EditorTheme.bodyText : EditorTheme.secondaryText)
                        if !missing, asset.kind == .video || asset.kind == .audio {
                            MediaDurationBadge(path: absolutePath(asset), plain: true)
                        }
                    }
                    .font(.appUI(size: 11))
                }
                Spacer(minLength: 4)
                if hovered {
                    if missing, scope == .project {
                        Button(appLocalized("重新关联")) { relink(asset) }.buttonStyle(.plain).font(.appUI(size: 12, weight: .semibold))
                    }
                    // Same actions as the grid card, in the same order.
                    EditorMediaCardActions(items: cardActions(asset, missing: missing, hovered: hovered, favorite: favorite))
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? EditorTheme.selectionWash : hovered ? EditorTheme.chrome(0.04) : .clear))
            .contentShape(Rectangle())
        }
        .onTapGesture { handleMediaTap(asset, missing: missing) }
        .onDrag { dragPayload(asset) }
        .contextMenu { EditorDeferredMenuContent { menu(asset, missing: missing) } }
    }

    /// Every card in every category offers the same thing: add it at the
    /// playhead, audition a sound, keep it in the library. The star stays
    /// visible once it is on, which is state rather than an invitation.
    private func cardActions(_ asset: MediaAsset, missing: Bool, hovered: Bool,
                             favorite: Bool) -> [EditorMediaCardActions.Item] {
        var items: [EditorMediaCardActions.Item] = []
        if hovered, !missing {
            if showsList { items.append(.init(id: "place", symbol: "plus", help: "添加到播放头") { place(asset) }) }
            if asset.kind == .audio {
                let path = absolutePath(asset)
                let playing = audition.playingPath == path
                items.append(.init(id: "audition", symbol: playing ? "stop.fill" : "play.fill",
                                   help: playing ? "停止试听" : "试听") {
                    // One sound at a time, and auditioning says nothing about
                    // what the monitor should be showing.
                    monitor.playback.pause()
                    audition.toggle(path)
                })
            }
        }
        if hovered || favorite {
            items.append(.init(id: "favorite", symbol: favorite ? "star.fill" : "star",
                               help: favorite ? "取消收藏" : "收藏，所有项目都能在素材库里找到它",
                               tint: favorite ? EditorTheme.focus : .white) { toggleFavorite(asset) })
        }
        return items
    }

    @ViewBuilder
    private func menu(_ asset: MediaAsset, missing: Bool) -> some View {
        if !missing { Button(appLocalized("添加到播放头")) { place(asset) } }
        Button(appLocalized(library.isFavorite(absolutePath(asset)) ? "取消收藏" : "收藏")) { toggleFavorite(asset) }
        if scope == .project { Button(appLocalized("重新关联")) { relink(asset) } }
        Button(appLocalized("在访达中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absolutePath(asset))])
        }
        Divider()
        let targets = mediaSelection.targets(for: asset.id)
        organizeMenu(targets)
        Divider()
        let title = targets.count > 1 ? "移除所选素材"
            : libraryEntry(asset).map { $0.kind == .video || $0.ownedFiles.isEmpty ? "从素材库移除" : "移到废纸篓" } ?? "从素材箱移除"
        Button(appLocalized(title), role: .destructive) {
            removeSelection(targets)
        }
    }

    private func kindName(_ kind: MediaAssetKind) -> String {
        switch kind {
        case .video: appLocalized("视频")
        case .image: appLocalized("图片")
        case .audio: appLocalized("音频")
        case .animation: appLocalized("动效")
        }
    }

    // MARK: Removal

    /// Delete is how a card is removed; the cards themselves carry no
    /// remove button, so nothing is ever one stray click from going.
    private func deleteSelection() {
        monitor.returnToProgramme()
        removeSelection()
    }

    private func removeSelection(_ targets: Set<UUID>? = nil) {
        let selected = targets ?? selection
        guard !selected.isEmpty else { return }
        monitor.returnToProgramme()
        if scope == .library {
            if let path = audition.playingPath, library.entries.contains(where: { selected.contains($0.id) && $0.path == path }) { audition.stop() }
            library.remove(selected)
            selection.subtract(selected)
        } else {
            let sourceIDs = Set(recordingSources.map(\.id)).intersection(selected)
            let assetIDs = Set(allAssets.map(\.id)).intersection(selected)
            if let path = audition.playingPath, allAssets.contains(where: {
                assetIDs.contains($0.id) && ProjectFiles.resolve($0.path) == path
            }) { audition.stop() }
            editorStore.removeProjectMedia(assets: assetIDs, recordings: sourceIDs) {
                selection.subtract(selected)
            }
        }
    }

    /// Points the asset and every clip using its old path at the new file.
    private func relink(_ asset: MediaAsset) {
        let package = ProjectFiles.package
        AppFilePanel.open(configure: { panel in
            panel.message = asset.name
        }) { urls in
            guard let url = urls?.first, ProjectFiles.package == package else { return }
            guard MediaAssetKind.kind(forExtension: url.pathExtension) == asset.kind else {
                editorStore.reportError?(appLocalized("请选择相同类型的素材。"))
                return
            }
            Task { @MainActor in
                do {
                    let end = asset.kind == .video ? try await OverlayVideoSource.end(of: url) : nil
                    var aspect: Double?
                    if asset.kind == .video, let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first {
                        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
                        let rect = CGRect(origin: .zero, size: size).applying(transform)
                        if rect.height > 0, rect.width > 0 { aspect = rect.width / rect.height }
                    } else if asset.kind == .image {
                        aspect = await Task.detached { ImageMediaFrameCache.shared.information(at: url)?.aspectRatio }.value
                        guard aspect != nil else { throw CocoaError(.fileReadCorruptFile) }
                    }
                    guard ProjectFiles.package == package else { return }
                    let next = try editorStore.project.timeline.relinking(asset, to: ProjectFiles.portable(url.path),
                                                                          fileEnd: end, aspect: aspect)
                    EditorMediaPresence.shared.invalidate(absolutePath(asset))
                    EditorMediaPresence.shared.invalidate(url.path)
                    if next != editorStore.project.timeline {
                        try editorStore.replaceTimeline(with: next, actionName: "重新关联素材")
                    }
                } catch {
                    editorStore.reportError?(appErrorDescription(error))
                }
            }
        }
    }
}

/// Length of a video or audio file, loaded once and cached.
private struct MediaDurationBadge: View {
    let path: String
    var plain = false
    @State private var seconds: Double?

    var body: some View {
        let resolved = seconds ?? MediaThumbnailCache.shared.cachedDuration(for: path)
        Group {
            if let resolved {
                let text = EditorMediaTimeBadge.duration(resolved)
                if plain {
                    Text(text).monospacedDigit()
                } else {
                    EditorMediaTimeBadge(text: text)
                }
            }
        }
        .task(id: path) {
            seconds = MediaThumbnailCache.shared.cachedDuration(for: path)
            let duration = await MediaThumbnailCache.shared.duration(for: path)
            if !Task.isCancelled { seconds = duration }
        }
    }
}

/// One player for auditioning audio in the bin.
@MainActor
final class MediaAudition: ObservableObject {
    static let shared = MediaAudition()
    @Published private(set) var playingPath: String?
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private let makePlayer: (AVPlayerItem) -> AVPlayer

    init(makePlayer: @escaping (AVPlayerItem) -> AVPlayer = { AVPlayer(playerItem: $0) }) {
        self.makePlayer = makePlayer
    }

    func toggle(_ path: String, failure: (@MainActor (String) -> Void)? = nil) {
        if playingPath == path { stop(); return }
        stop()
        let item = AVPlayerItem(url: URL(fileURLWithPath: path))
        let player = makePlayer(item)
        self.player = player
        playingPath = path
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let item, self?.player?.currentItem === item else { return }
                self?.stop()
            }
        }
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            Task { @MainActor [weak self, weak observed] in
                guard let observed, self?.player?.currentItem === observed else { return }
                self?.stop()
                failure?(appLocalized("无法试听这段音频，请检查素材文件。"))
            }
        }
        player.play()
    }

    func stop() {
        guard player != nil || endObserver != nil || playingPath != nil else { return }
        statusObserver?.invalidate()
        statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        playingPath = nil
    }
}

/// What the file actually looks like: image thumbnail, video frame that
/// follows the pointer, Rive animation that plays while hovered, waveform.
private struct MediaPreview: View {
    let asset: MediaAsset
    let isHovered: Bool
    @State private var still: NSImage?
    @State private var live: NSImage?
    @State private var waveform: [Double] = []
    @State private var skim: Double?
    @Environment(\.editorIsActive) private var editorIsActive

    @Environment(\.binMotionSize) private var motionSize
    private var previewKey: String { MediaThumbnailCache.key(for: asset, motionSize: motionSize) }

    init(asset: MediaAsset, isHovered: Bool) {
        var resolved = asset
        resolved.path = ProjectFiles.resolve(asset.path)
        self.asset = resolved
        self.isHovered = isHovered
    }

    var body: some View {
        let resolvedStill = asset.kind == .audio ? nil : still ?? MediaThumbnailCache.shared.cachedThumbnail(for: asset, motionSize: motionSize)
        GeometryReader { proxy in
            ZStack {
                background
                if let image = live ?? resolvedStill {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: asset.kind == .animation ? .fit : .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else if asset.kind == .audio {
                    WaveformBars(
                        samples: waveform.isEmpty ? (MediaThumbnailCache.shared.cachedWaveform(for: asset) ?? []) : waveform,
                        ink: EditorTheme.accent.opacity(0.76)
                    )
                    .padding(.horizontal, 9).padding(.vertical, 12)
                }
                if asset.kind == .video, let skim, isHovered {
                    Rectangle().fill(.white).frame(width: 1.5)
                        .position(x: proxy.size.width * skim, y: proxy.size.height / 2)
                        .frame(height: proxy.size.height)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard asset.kind == .video else { return }
                switch phase {
                case let .active(point) where editorIsActive && isHovered:
                    skim = min(max(point.x / max(proxy.size.width, 1), 0), 1)
                case .active: break
                case .ended: skim = nil; live = nil
                }
            }
        }
        .task(id: previewKey) {
            still = nil; live = nil; waveform = []
            let cache = MediaThumbnailCache.shared
            if asset.kind == .audio {
                let values = await cache.waveform(for: asset)
                if !Task.isCancelled { waveform = values }
            } else {
                let result = await cache.thumbnail(for: asset, motionSize: motionSize)
                if !Task.isCancelled { still = result }
            }
        }
        .onChange(of: editorIsActive && isHovered) { _, active in
            if !active { skim = nil; live = nil }
        }
        .task(id: skim.map { "\(asset.path)|\($0.isFinite ? Int($0 * 40) : 0)|\(editorIsActive)" }) {
            guard editorIsActive, asset.kind == .video, let skim else { return }
            let frame = await MediaThumbnailCache.shared.videoFrame(for: asset, fraction: skim)
            if !Task.isCancelled { live = frame }
        }
        .task(id: asset.kind == .animation && isHovered && editorIsActive ? previewKey : nil) {
            guard asset.kind == .animation else { return }
            live = nil
            guard isHovered, editorIsActive else { return }
            // Passing across a row or changing filters should not boot WebKit.
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            await playMotion()
        }
    }

    private var background: some View {
        switch asset.kind {
        case .audio: AnyView(EditorTheme.selectionWash)
        case .animation: AnyView(EditorTheme.chrome(0.06))
        default: AnyView(EditorTheme.chrome(0.08))
        }
    }

    /// Plays the motion at ~30 fps on its own instance while hovered.
    @MainActor
    private func playMotion() async {
        let scene0 = MediaThumbnailCache.motionScene(for: asset, at: 0)
        let clock = ContinuousClock()
        let start = clock.now
        while !Task.isCancelled {
            let elapsed = start.duration(to: clock.now).components
            var scene = scene0
            scene.localTime = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if let image = await AnimationFrames.image(
                for: scene, frameRate: 30, pixelSize: motionSize, projectURL: nil) {
                let rendered = await Task.detached(priority: .userInitiated) {
                    MediaThumbnailCache.nsImage(from: image)
                }.value
                if !Task.isCancelled, let rendered {
                    live = rendered
                }
            }
            // Include WebKit snapshot time in the frame interval. A slow
            // render skips past deadlines instead of slowing down playback.
            let deadline = start.advanced(by: .seconds((floor(scene.localTime * 30) + 1) / 30))
            try? await clock.sleep(until: deadline)
        }
    }
}

struct WaveformBars: View {
    let samples: [Double]
    var ink: Color = .white.opacity(0.85)

    var body: some View {
        Bars(samples: samples).fill(ink).accessibilityHidden(true)
    }

    // Keep transients when fitting an entire song in a small tile. The
    // monitor, drag preview and shelf all use the same underlying samples.
    nonisolated static func peaks(_ values: [Double], columns: Int) -> [Double] {
        guard columns > 0, !values.isEmpty else { return [] }
        guard columns < values.count else { return values }
        return (0..<columns).map { index in
            let lo = index * values.count / columns
            let hi = (index + 1) * values.count / columns
            return values[lo..<hi].max() ?? 0
        }
    }

    private struct Bars: Shape {
        let samples: [Double]

        func path(in rect: CGRect) -> Path {
            var path = Path()
            guard !samples.isEmpty, rect.width.isFinite, rect.width > 0, rect.height > 0 else { return path }
            let values = WaveformBars.peaks(samples, columns: max(1, Int(rect.width / 3)))
            let step = rect.width / CGFloat(values.count)
            let bar = min(step * 0.62, 2.5)
            let gain = EditorTimelineWaveformPresentation.displayAmplitudeGain(samples: samples)
            for (index, value) in values.enumerated() {
                let level = value.isFinite ? min(max(value * gain, 0), 1) : 0
                let height = max(1, rect.height * level)
                let box = CGRect(x: rect.minX + (CGFloat(index) + 0.5) * step - bar / 2,
                                 y: rect.midY - height / 2, width: bar, height: height)
                path.addRoundedRect(in: box, cornerSize: CGSize(width: bar / 2, height: bar / 2))
            }
            return path
        }
    }
}

actor MediaThumbnailDecodeGate {
    static let shared = MediaThumbnailDecodeGate(limit: 3)
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        permits = max(limit, 1)
    }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

actor MediaThumbnailCache {
    static let shared = MediaThumbnailCache()
    private final class Entry {
        let version: String
        let image: NSImage
        init(_ version: String, _ image: NSImage) { self.version = version; self.image = image }
    }
    private nonisolated(unsafe) let images: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 180
        cache.totalCostLimit = 96 * 1_024 * 1_024
        return cache
    }()
    private nonisolated(unsafe) let recordingImages: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    private let metadataLock = OSAllocatedUnfairLock(initialState: MetadataCache())
    private struct MetadataCache: Sendable {
        var waveforms: [String: (version: String, samples: [Double])] = [:]
        var durations: [String: (version: String, seconds: Double)] = [:]
    }
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let videoDecodeGate = MediaThumbnailDecodeGate.shared

    /// WebKit lays the page out at the requested aspect before rasterizing it.
    /// Fit that result in the tile instead of using the tile as a CSS viewport.
    nonisolated static func motionSize(canvas: CanvasStyle, source: CGSize?) -> CGSize {
        let crop = canvas.crop.clamped()
        let adaptive = source.flatMap { size -> Double? in
            guard size.width > 0, size.height > 0 else { return nil }
            return size.width / size.height * crop.width / crop.height
        }
        let ratio = canvas.resolvedFixedAspectRatio ?? adaptive ?? 16.0 / 9
        let width = min(320.0, 320 * ratio)
        return CGSize(width: max(2, width.rounded()), height: max(2, (width / ratio).rounded()))
    }

    nonisolated static func key(for asset: MediaAsset, motionSize: CGSize) -> String {
        let path = ProjectFiles.resolve(asset.path)
        return asset.kind == .animation ? "\(path)\0\(Int(motionSize.width))x\(Int(motionSize.height))" : path
    }

    nonisolated func cachedThumbnail(for asset: MediaAsset, motionSize: CGSize = .init(width: 320, height: 180)) -> NSImage? {
        images.object(forKey: Self.key(for: asset, motionSize: motionSize) as NSString)?.image
    }

    nonisolated func cachedRecordingThumbnail(for url: URL) -> NSImage? {
        recordingImages.object(forKey: url.path as NSString)?.image
    }

    nonisolated func cachedDuration(for path: String) -> Double? {
        metadataLock.withLock { $0.durations[path]?.seconds }
    }

    nonisolated func cachedWaveform(for asset: MediaAsset) -> [Double]? {
        let path = ProjectFiles.resolve(asset.path)
        return metadataLock.withLock { $0.waveforms[path]?.samples }
    }

    func recordingThumbnail(for url: URL) async -> NSImage? {
        let key = url.path as NSString
        let version = MediaFileRevision.key(url)
        if let cached = recordingImages.object(forKey: key), cached.version == version { return cached.image }
        await Self.videoDecodeGate.acquire()
        if Task.isCancelled {
            await Self.videoDecodeGate.release()
            return nil
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 200)
        let cg = try? await generator.image(at: .zero).image
        await Self.videoDecodeGate.release()
        guard let cg, !Task.isCancelled else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let cost = max(cg.width * cg.height * 4, 1)
        recordingImages.setObject(Entry(version, image), forKey: key, cost: cost)
        return image
    }

    /// A preview-only scene with its own renderer instance id per file.
    nonisolated static func motionScene(for asset: MediaAsset, at time: Double) -> FrameAnimationScene {
        var clip = AnimationClip(id: asset.id, timing: OverlayTiming(startTime: 0, duration: 3600), sourcePath: asset.path)
        clip.width = 1
        return FrameAnimationScene(clip: clip, at: time)
    }

    nonisolated static func nsImage(from image: CIImage, motionPoster: Bool = false) -> NSImage? {
        guard let frame = context.createCGImage(image, from: image.extent) else { return nil }
        let cg = motionPoster ? posterDetail(frame) : frame
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// An annotation can occupy one corner of an otherwise transparent page.
    /// Inspect the small, already rendered still once, off the main thread.
    /// Hover playback, the monitor and composition retain the original framing.
    nonisolated static func posterDetail(_ frame: CGImage) -> CGImage {
        let w = frame.width, h = frame.height
        guard w <= 512, h <= 512, frame.bitsPerComponent == 8, frame.bitsPerPixel == 32,
              let data = frame.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= frame.bytesPerRow * h else { return frame }
        let alpha: Int
        let little = frame.bitmapInfo.contains(.byteOrder32Little)
        switch frame.alphaInfo {
        case .first, .premultipliedFirst: alpha = little ? 3 : 0
        case .last, .premultipliedLast: alpha = little ? 0 : 3
        default: return frame
        }
        var left = w, top = h, right = -1, bottom = -1
        for y in 0..<h {
            let row = bytes + y * frame.bytesPerRow + alpha
            for x in 0..<w where row[x * 4] > 3 {
                left = min(left, x); top = min(top, y)
                right = max(right, x); bottom = max(bottom, y)
            }
        }
        let width = right - left + 1, height = bottom - top + 1
        guard width >= 4, height >= 4, width * 2 <= w, height * 2 <= h else { return frame }
        // Preserve a little breathing room and avoid magnifying tiny marks excessively.
        let pad = CGFloat(max(4, max(width, height) / 8))
        let content = CGRect(x: left, y: top, width: width, height: height)
        let crop = content.insetBy(dx: -max(pad, (CGFloat(w) / 4 - content.width) / 2),
                                   dy: -max(pad, (CGFloat(h) / 4 - content.height) / 2))
            .integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return frame.cropping(to: crop) ?? frame
    }

    func thumbnail(for asset: MediaAsset, motionSize: CGSize = .init(width: 320, height: 180)) async -> NSImage? {
        let url = ProjectFiles.url(asset.path)
        let cacheKey = Self.key(for: asset, motionSize: motionSize) as NSString
        let version = MediaFileRevision.key(url)
        if let cached = images.object(forKey: cacheKey), cached.version == version { return cached.image }
        var asset = asset
        asset.path = url.path
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var result: NSImage?
        switch asset.kind {
        case .image:
            result = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: 400,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                      ] as CFDictionary) else { return nil as NSImage? }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
        case .video:
            result = await videoFrame(for: asset, fraction: 0.1)
        case .animation:
            let scene = Self.motionScene(for: asset, at: 1)
            if let image = await AnimationFrames.image(
                for: scene, frameRate: 30, pixelSize: motionSize, projectURL: nil) {
                result = await Task.detached(priority: .utility) {
                    Self.nsImage(from: image, motionPoster: true)
                }.value
            }
        case .audio:
            return nil
        }
        if let result {
            let cost = max(Int(result.size.width * result.size.height * 4), 1)
            images.setObject(Entry(version, result), forKey: cacheKey, cost: cost)
        }
        return result
    }

    func videoFrame(for asset: MediaAsset, fraction: Double) async -> NSImage? {
        await Self.frame(path: ProjectFiles.resolve(asset.path), fraction: fraction)
    }

    private nonisolated static func frame(path: String, fraction: Double) async -> NSImage? {
        await videoDecodeGate.acquire()
        if Task.isCancelled {
            await videoDecodeGate.release()
            return nil
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 400, height: 400)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let time = CMTime(seconds: max(duration * fraction, 0), preferredTimescale: 600)
        let cg = try? await generator.image(at: time).image
        await videoDecodeGate.release()
        guard let cg, !Task.isCancelled else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func duration(for path: String) async -> Double? {
        let url = URL(fileURLWithPath: path)
        let version = MediaFileRevision.key(url)
        if let cached = metadataLock.withLock({ $0.durations[path] }), cached.version == version { return cached.seconds }
        guard let seconds = try? await AVURLAsset(url: url).load(.duration).seconds,
              seconds.isFinite, seconds > 0 else { return nil }
        metadataLock.withLock { $0.durations[path] = (version, seconds) }
        return seconds
    }

    func waveform(for asset: MediaAsset) async -> [Double] {
        let url = ProjectFiles.url(asset.path)
        let version = MediaFileRevision.key(url)
        if let cached = metadataLock.withLock({ $0.waveforms[url.path] }), cached.version == version {
            return cached.samples
        }
        // Reuse any active timeline read. Keep only a small envelope in
        // the library so scrolling through a large bin stays inexpensive.
        guard !Task.isCancelled, let input = EditorMediaInput(url),
              let data = await TimelineAudioWaveformCache.shared.waveform(for: input) else { return [] }
        let samples = WaveformBars.peaks(data.samples, columns: 200)
        if !Task.isCancelled { metadataLock.withLock { $0.waveforms[url.path] = (version, samples) } }
        return samples
    }
}

extension EditorStore {
    func removeUnusedMedia() {
        removeBinAssets(keeping: project.usedBinAssetIDs, action: "移除未使用的素材")
    }

    func removeAllMedia() {
        removeBinAssets(keeping: [], action: "移除素材")
    }

    private func removeBinAssets(keeping ids: Set<UUID>, action: String) {
        let keep = ids.union(hiddenRecordingAssetIDs)
        var timeline = project.timeline
        timeline.mediaAssets.removeAll { !keep.contains($0.id) }
        do { try replaceTimeline(with: timeline, actionName: action) }
        catch { reportError?(appErrorDescription(error)) }
    }
}

/// Filter, tile size and view mode, pinned to the bottom of the media page.
struct EditorMediaBottomBar: View {
    let editorStore: EditorStore
    @AppStorage("editor.mediaLibrary.list") private var showsList = false
    @AppStorage("editor.mediaLibrary.tileWidth") private var tileWidth = 120.0

    var body: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                toggle(.grid, label: "网格", active: !showsList) { showsList = false }
                toggle(.list, label: "列表", active: showsList) { showsList = true }
            }
            .appSelectionIndicator(showsList) {
                RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                    .fill(EditorTheme.selectionWash)
            }
            EditorActionMenu(title: "素材箱", items: legacyRecordingMenu + [
                .action("放大缩略图", isEnabled: !showsList && tileWidth < 200) { tileWidth = min(tileWidth + 30, 200) },
                .action("缩小缩略图", isEnabled: !showsList && tileWidth > 80) { tileWidth = max(tileWidth - 30, 80) },
                .separator,
                .action("打开包装模板文件夹") {
                    openFolder(MotionTemplateLibrary.folder)
                },
                .action("打开共享素材文件夹") {
                    openFolder(AssetLibrary.sharedMediaFolder)
                },
                .separator,
                .action("移除未使用的素材") { editorStore.removeUnusedMedia() },
                .action("全部移除…") { confirmRemoveAll() }
            ]) {
                EditorToolbarIconSurface(systemName: "ellipsis")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background { EditorTheme.panelSurface.onTapGesture { editorStore.clearWorkspaceSelection() } }
        .overlay(alignment: .top) { Rectangle().fill(EditorTheme.hairline).frame(height: 1) }
    }

    private var legacyRecordingMenu: [RecorderMenuItem] {
        let legacy = editorStore.project.legacyRecordingAssetIDs
        guard !legacy.isEmpty else { return [] }
        let selection = editorStore.mediaSelection
        return [
            .action(String(format: appLocalized("显示旧录制附带的素材（%ld）"), legacy.count),
                    isOn: selection.showsLegacyRecordingAssets) {
                selection.showsLegacyRecordingAssets.toggle()
                if !selection.showsLegacyRecordingAssets {
                    selection.ids.subtract(legacy)
                }
            },
            .separator
        ]
    }

    private func openFolder(_ url: URL) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        } catch { editorStore.reportError?(error.localizedDescription) }
    }

    private func confirmRemoveAll() {
        Task { @MainActor in
            let response = await AppDialogPresenter.response(to: AppDialog(
                title: "移除全部素材？",
                message: "只从素材箱移除，不删除文件，也不影响已放到时间线上的片段。可以撤销。",
                symbol: "trash",
                actions: [
                    .init(id: "cancel", title: "取消", role: .cancel),
                    .init(id: "remove", title: "全部移除", role: .destructive)
                ]
            ))
            if response.actionID == "remove" { editorStore.removeAllMedia() }
        }
    }

    private func toggle(_ icon: AppLineIcon.Kind, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            AppLineIcon(kind: icon, size: 13)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .appSelectionAnchor(active)
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control, showsHover: !active))
        .foregroundStyle(active ? EditorTheme.primaryText : EditorTheme.secondaryText)
        .help(appLocalized(label))
        .accessibilityLabel(appLocalized(label))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Removing from the library touches files, which the timeline's ⌘Z cannot
/// put back, so the removal says what it did and offers one click back.
private struct EditorLibraryRemovalNotice: View {
    @ObservedObject private var library = AssetLibrary.shared

    var body: some View {
        if let removal = library.lastRemoval {
            let count = removal.entries.count
            HStack(spacing: 8) {
                Text(removal.trashed.isEmpty
                     ? String(format: appLocalized("已从素材库移除 %ld 项"), count)
                     : String(format: appLocalized("已从素材库移除 %ld 项，文件已移到废纸篓"), count))
                    .font(.appUI(size: 12))
                    .foregroundStyle(EditorTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button(appLocalized("撤销")) { library.undoLastRemoval() }.buttonStyle(.editorGhost)
            }
            .padding(.leading, 11).padding(.trailing, 5).padding(.vertical, 6)
            .modifier(EditorFloatingSurface())
            .padding(.horizontal, 12).padding(.bottom, 10)
            .transition(.opacity)
            .task(id: removal) {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                library.forgetLastRemoval()
            }
        }
    }
}

/// A library tab: the whole tab (not just its word) is the target, with a
/// soft hover wash so it is obvious what a click will hit.
private struct LibraryFilterChip: View {
    let title: String
    let selected: Bool
    let selection: Namespace.ID
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.appUI(size: 13, weight: .medium))
                .foregroundStyle(selected || hovered ? EditorTheme.primaryText : EditorTheme.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    hovered && !selected ? EditorTheme.chrome(EditorStateWash.hover) : .clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .fixedSize()
        }
        .buttonStyle(.plain)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(RecordingDesign.fill2)
                    .matchedGeometryEffect(id: "category", in: selection)
                    .transition(.identity)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovered = $0 }
        .animation(SpringMotion.micro, value: hovered)
    }
}

private struct LibraryScopeButton: View {
    let title: String
    let count: Int
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.appUI(size: 13, weight: .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.appUI(size: 11).monospacedDigit())
                        .foregroundStyle(selected || hovered ? EditorTheme.primaryText.opacity(0.72) : EditorTheme.secondaryText)
                }
            }
            .foregroundStyle(selected || hovered ? EditorTheme.primaryText : EditorTheme.secondaryText)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background {
                RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                    .fill(hovered && !selected ? EditorTheme.chrome(EditorStateWash.hover) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .appSelectionAnchor(selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovered = $0 }
        .animation(SpringMotion.micro, value: hovered)
    }
}


/// File presence for media tiles, checked once per path and refreshed when
/// the app returns to the foreground; a tile never touches the disk in body.
@MainActor
final class EditorMediaPresence {
    static let shared = EditorMediaPresence()
    private var missing: [String: Bool] = [:]
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.missing.removeAll() }
        }
    }

    func isMissing(_ path: String) -> Bool {
        if let known = missing[path] { return known }
        let value = !FileManager.default.fileExists(atPath: path)
        missing[path] = value
        return value
    }

    func invalidate(_ path: String) { missing.removeValue(forKey: path) }
}

/// Reference storage for media card rects and content origin used only by
/// marquee drag hit-testing, avoiding SwiftUI state invalidations while scrolling.
private final class EditorMediaGeometryBox {
    var itemFrames: [UUID: CGRect] = [:]
    var contentTop: CGFloat = .infinity
}

/// Detects rapid double-clicks on a media card without adding SwiftUI's
/// 300-500 ms double-tap disambiguation delay to single clicks.
@MainActor
private final class EditorMediaTapTracker {
    private var lastID: UUID?
    private var lastTime: TimeInterval = 0

    func reset() { lastID = nil }

    func registerTap(id: UUID) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = lastID == id && (now - lastTime) <= NSEvent.doubleClickInterval
        if isDouble {
            lastID = nil
            lastTime = 0
        } else {
            lastID = id
            lastTime = now
        }
        return isDouble
    }
}

/// Isolates hover state to an individual media tile or row so pointer motion
/// across the library does not re-evaluate the entire grid.
private struct EditorHoverStateContainer<Content: View>: View {
    let animated: Bool
    @ViewBuilder let content: (Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        content(isHovered)
            .onHover { inside in
                if animated {
                    withAnimation(SpringMotion.micro) { isHovered = inside }
                } else {
                    isHovered = inside
                }
            }
    }
}

/// The grid's own width, so adaptive columns can be clamped to what the panel
/// actually offers rather than to the remembered thumbnail size.
private struct EditorMediaGridWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
