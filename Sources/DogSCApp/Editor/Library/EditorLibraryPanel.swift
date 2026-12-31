import AVFoundation
import AppKit
import ImageIO
import os
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct LibraryPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

struct BinMotionSizeKey: EnvironmentKey {
    static let defaultValue = CGSize(width: 320, height: 180)
}

extension EnvironmentValues {
    var binMotionSize: CGSize {
        get { self[BinMotionSizeKey.self] }
        set { self[BinMotionSizeKey.self] = newValue }
    }

    var libraryPageActive: Bool {
        get { self[LibraryPageActiveKey.self] }
        set { self[LibraryPageActiveKey.self] = newValue }
    }
}

struct LibraryPageReveal: ViewModifier {
    let active: Bool
    let reduced: Bool
    static let enter = Animation.timingCurve(0.19, 0.78, 0.22, 1, duration: 0.18).delay(0.065)
    static let leave = Animation.easeOut(duration: 0.075)
    static let reset = Animation.linear(duration: 0).delay(0.075)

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

struct EditorLibraryPanel: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.editorStore === rhs.editorStore && lhs.mediaSession === rhs.mediaSession && lhs.restingClock === rhs.restingClock
        }
    }
    enum Page: String, CaseIterable, Identifiable {
        case media = "素材"
        case titles = "标题"
        case subtitles = "字幕"
        case sound = "声音"
        case ai = "AI"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ai: appLocalized("助手")
            case .sound: appLocalized("配乐")
            default: appLocalized(rawValue)
            }
        }
        var heading: String { self == .sound ? appLocalized("配乐与音效") : title }
    }

    static let pageKey = "editor.libraryPanel.page"
    static func lastPage(in defaults: UserDefaults = .standard) -> Page {
        let raw = defaults.string(forKey: pageKey) ?? ""
        if raw == "图层" { return .titles }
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
    final class Visits { var pages: Set<Page> = [] }
    @State private var visits = Visits()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var motionSize: CGSize {
        let project = editorStore.project
        let source = project.canvas.resolvedFixedAspectRatio == nil
            ? mediaSession?.canvasSourceSize(for: project) : nil
        return MediaThumbnailCache.motionSize(canvas: project.canvas, source: source)
    }

    var page: Page { editorStore.libraryPage }

    var body: some View {
        HStack(spacing: 0) {
            EditorLibraryRail(selected: page) { item in
                if item == page { onCollapse() } else { editorStore.libraryPage = item }
            }
            Rectangle().fill(EditorTheme.hairline).frame(width: 1)
            pageContent
        }
    }

    var pageContent: some View {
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
                                           onImport: importFiles, command: command)
                        .equatable()
                        .environment(\.binMotionSize, motionSize)
                        .overlay(alignment: .bottom) { EditorLibraryRemovalNotice() }
                        if !editorStore.project.sources.isEmpty || !editorStore.previewProject.timeline.mediaAssets.isEmpty || !AssetLibrary.shared.entries.isEmpty {
                            EditorMediaBottomBar(editorStore: editorStore)
                        }
                    }
                }
                ForEach([Page.titles, .sound]) { item in
                    pageLayer(item) {
                        EditorClipShelf(page: item, store: editorStore, command: command)
                    }
                }
                pageLayer(.subtitles) {
                    ScrollView {
                        EditorTextLibrary(editorStore: editorStore) { editorStore.libraryPage = .ai }.padding(12)
                    }
                    .scrollIndicators(.never)
                }
                pageLayer(.ai) {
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

    func pageLayer<Content: View>(_ item: Page, @ViewBuilder content: () -> Content) -> some View {
        let active = item == page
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

    var header: some View {
        HStack(spacing: 5) {
            Text(page.heading)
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
                    HStack(spacing: 4) {
                        AppLineIcon(kind: .plus, size: 13)
                        Text(appLocalized("导入")).font(EditorTypography.controlLabel).lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .foregroundStyle(EditorTheme.focus)
                    .background(EditorTheme.selectionWash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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

    func importDrop(_ providers: [NSItemProvider], destination: UUID?) -> Bool {
        return EditorMediaDrag.readAll(providers,
            onFailure: { editorStore.reportError?(appLocalized("无法读取拖入的素材，请重新拖入。")) }) { items in
            let urls = items.compactMap { item -> URL? in
                if case let .file(url) = item { return url }
                return nil
            }
            importIntoBin(urls, destination: destination)
        }
    }

    func importIntoBin(_ urls: [URL], destination: UUID?) {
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

    func importFiles() {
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

