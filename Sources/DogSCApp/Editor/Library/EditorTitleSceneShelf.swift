import AVFoundation
import RecorderCore
import SwiftUI

struct EditorTitleSceneShelf: View {
    let store: EditorStore
    var fileDropTargeted = false
    let command: (EditorShelfCommand) -> Void
    @State private var mineOpen = false
    @State private var expanded: TitleScene.Folder?
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var motion: Animation? {
        reduce ? nil : .timingCurve(0.22, 0.8, 0.22, 1, duration: 0.215)
    }

    var body: some View {
        GeometryReader { geometry in
            let height = max(44, min(55, floor((geometry.size.height - 225) / 9)))
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 6) {
                        Button { command(.addTitle(TitleCard(text: appLocalized("输入标题")))) } label: {
                            HStack(spacing: 9) {
                                AppLineIcon(kind: .text, size: 16).foregroundStyle(EditorTheme.bodyText)
                                Text(appLocalized("添加标题")).font(EditorTypography.controlLabel)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(height: 34)
                            .foregroundStyle(EditorTheme.primaryText)
                            .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
                            .contentShape(Rectangle())
                        }.buttonStyle(.editorToolbarPress)
                        EditorTitleShelf { command(.addTitle($0)) }
                        Rectangle().fill(EditorTheme.hairline).frame(height: 0.75).padding(.vertical, 7)

                        VStack(spacing: 0) {
                            EditorShelfFolder(name: "我的模板", open: mineOpen, height: height) {
                                withAnimation(motion) {
                                    mineOpen.toggle()
                                    expanded = nil
                                } completion: {
                                    if mineOpen { withAnimation(motion) { proxy.scrollTo("mine", anchor: .top) } }
                                }
                            } sample: {
                                HStack(spacing: 4) {
                                    Spacer(minLength: 0)
                                    if fileDropTargeted {
                                        HStack(spacing: 4) {
                                            AppLineIcon(kind: .download, size: 14)
                                            Text(verbatim: "." + TitleTemplate.fileExtension)
                                                .font(EditorTypography.controlLabel)
                                        }.foregroundStyle(EditorTheme.focus)
                                    } else if store.titleLibrary.entries.isEmpty {
                                        Text(appLocalized("新建或导入")).font(EditorTypography.caption)
                                            .foregroundStyle(EditorTheme.secondaryText)
                                    } else {
                                        ForEach(store.titleLibrary.entries.prefix(2)) { entry in
                                            TitleTemplateThumbnail(library: store.titleLibrary, entry: entry)
                                                .frame(width: 40, height: 23)
                                                .clipShape(RoundedRectangle(cornerRadius: 4)).id(entry.digest)
                                        }
                                        Text(String(store.titleLibrary.entries.count))
                                            .font(EditorTypography.caption.monospacedDigit())
                                            .foregroundStyle(EditorTheme.secondaryText).frame(minWidth: 12)
                                    }
                                }
                            }
                            .id("mine")
                            .overlay {
                                if fileDropTargeted {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(EditorTheme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                                        .allowsHitTesting(false)
                                }
                            }
                            .accessibilityIdentifier("editor.titles.mine")
                            .contextMenu {
                                Button(appLocalized("新建模板…")) { store.presentTitle(.blank()) }
                                Button(appLocalized("导入模板…")) { store.importTitleTemplate() }
                            }
                            if mineOpen {
                                TitleTemplateShelf(store: store, columns: geometry.size.width >= 515 ? 3 : 2,
                                                   fileDropTargeted: fileDropTargeted,
                                                   command: command).transition(.opacity)
                            }
                        }.clipped()

                        ForEach(TitleScene.Folder.allCases) { folder in
                            let open = expanded == folder
                            VStack(spacing: 0) {
                                EditorShelfFolder(name: folder.rawValue, open: open, height: height) {
                                    withAnimation(motion) {
                                        mineOpen = false
                                        expanded = open ? nil : folder
                                    } completion: {
                                        if expanded == folder {
                                            withAnimation(motion) { proxy.scrollTo(folder, anchor: .top) }
                                        }
                                    }
                                } sample: {
                                    HStack(spacing: 4) {
                                        Spacer(minLength: 0)
                                        ForEach(folder.scenes.prefix(2)) { scene in
                                            TitleScenePoster(scene: scene)
                                                .frame(width: 40, height: 23)
                                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                        }
                                        Text("\(folder.scenes.count)").font(EditorTypography.caption.monospacedDigit())
                                            .foregroundStyle(EditorTheme.secondaryText).frame(minWidth: 12)
                                    }
                                }
                                .accessibilityIdentifier("editor.titles.folder." + folder.rawValue)
                                .id(folder)
                                if open {
                                    let count = geometry.size.width >= 515 ? 3 : 2
                                    let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: count)
                                    LazyVGrid(columns: columns, spacing: 8) {
                                        ForEach(folder.scenes) { scene in
                                            TitleSceneTile(scene: scene, customize: { store.presentTitle(.builtIn(scene)) }) { main in
                                                command(.titleScene(scene, onMain: main))
                                            }
                                        }
                                    }
                                    .padding(.top, 8).padding(.bottom, 6)
                                    .transition(.opacity)
                                }
                            }.clipped()
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 14)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: store.revealTitleTemplate, initial: true) { _, id in
                    guard id != nil else { return }
                    store.revealTitleTemplate = nil
                    mineOpen = true
                    expanded = nil
                    Task { @MainActor in
                        await Task.yield()
                        withAnimation(motion) { proxy.scrollTo("mine", anchor: .top) }
                    }
                }
            }
        }
    }
}

private struct TitleSceneTile: View {
    let scene: TitleScene
    let customize: () -> Void
    let place: (Bool) -> Void
    @Environment(\.libraryPageActive) private var active
    @Environment(\.editorIsActive) private var editorActive
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var hovered = false
    @State private var playing = false

    private var preview: Bool { active && editorActive && hovered && !reduce && !SpringMotion.reducesMotion }

    var body: some View {
        face
        .onTapGesture { place(!scene.isOverlay) }
        .onDrag {
            hovered = false
            return EditorMediaDrag.provider(for: .titleScene(scene))
        } preview: {
            TitleScenePoster(scene: scene).frame(width: 144, height: 81)
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .contextMenu {
            if !scene.isOverlay { Button(appLocalized("插入到主轨")) { place(true) } }
            Button(appLocalized("叠加到画面")) { place(false) }
            Divider()
            Button(appLocalized("自定义为新模板…"), action: customize)
        }
        .overlay(alignment: .topTrailing) {
            if hovered {
                Button(action: customize) {
                    AppLineIcon(kind: .pencil, size: 13)
                        .foregroundStyle(EditorTheme.primaryText)
                        .frame(width: 24, height: 24)
                        .background(EditorTheme.panelSurface, in: Circle())
                        .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                        .contentShape(Circle())
                }.buttonStyle(.editorToolbarPress)
                    .help(appLocalized("自定义为新模板…"))
                    .padding(6)
            }
        }
        .background(EditorShelfHoverArea(hovered: $hovered))
        .task(id: preview) {
            playing = false
            guard preview else { return }
            do {
                try await Task.sleep(for: .milliseconds(125))
                playing = true
            } catch {}
        }
        .onChange(of: active) { _, shown in if !shown { hovered = false } }
        .onDisappear { hovered = false }
        .help(name + " · " + purpose + "\n" + appLocalized("点按添加，或拖到画布、时间线"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + " · " + purpose)
        .accessibilityIdentifier("editor.titles.scene." + scene.rawValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { place(!scene.isOverlay) }
        .accessibilityAction(named: Text(appLocalized("自定义为新模板…"))) { customize() }
    }

    private var name: String { appLocalized(scene.definition.name) }
    private var purpose: String { appLocalized(scene.isOverlay ? "叠加到画面" : "插入到主轨") }
    private var duration: String {
        let seconds = scene.definition.duration.formatted(.number.precision(.fractionLength(0...2)))
        return seconds + "s"
    }

    private var face: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(spacing: 0) {
            Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                .overlay { TitleScenePoster(scene: scene) }
                .overlay {
                    if preview && playing {
                        TitleSceneMovie(url: scene.previewURL)
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
            HStack(spacing: 4) {
                AppLineIcon(kind: scene.isOverlay ? .text : .film, size: 13)
                    .foregroundStyle(hovered ? EditorTheme.focus : EditorTheme.secondaryText)
                Text(verbatim: name).font(EditorTypography.caption).lineLimit(1).minimumScaleFactor(0.84)
                    .foregroundStyle(hovered ? EditorTheme.focus : EditorTheme.primaryText)
                Spacer(minLength: 0)
                Text(verbatim: duration)
                    .font(.appUI(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            .frame(height: 28).padding(.horizontal, 7)
        }
        .background(hovered ? EditorTheme.selectionWash : EditorTheme.controlWell)
        .clipShape(shape)
        .overlay { if hovered { shape.strokeBorder(EditorTheme.accent, lineWidth: 1.25) } }
        .contentShape(Rectangle())
    }
}

/// Small silent movies are only used here. No editing surface, project file
/// or audio session is needed for a hover. Static tiles share one still.
@MainActor
enum TitleScenePosters {
    private static var images: [TitleScene: NSImage] = [:]
    private static var requests: [TitleScene: Task<NSImage?, Never>] = [:]

    static func cached(_ scene: TitleScene) -> NSImage? { images[scene] }

    static func image(_ scene: TitleScene) async -> NSImage? {
        if let image = images[scene] { return image }
        if let request = requests[scene] { return await request.value }
        let request = Task { @MainActor () -> NSImage? in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: scene.previewURL))
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 24)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            let time = CMTime(seconds: scene.definition.poster, preferredTimescale: 600)
            guard let (cg, _) = try? await generator.image(at: time) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        requests[scene] = request
        let image = await request.value
        requests[scene] = nil
        images[scene] = image
        return image
    }
}

private struct TitleScenePoster: View {
    let scene: TitleScene
    @Environment(\.libraryPageActive) private var active
    @State private var poster: NSImage?

    var body: some View {
        ZStack {
            EditorTheme.controlWell
            if let image = poster ?? TitleScenePosters.cached(scene) {
                Image(nsImage: image).resizable().scaledToFill()
            }
        }
        .clipped()
        .task(id: active ? scene : nil) {
            guard active else { return }
            let image = await TitleScenePosters.image(scene)
            if !Task.isCancelled { poster = image }
        }
    }
}

private struct TitleSceneMovie: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> Surface { Surface(url: url) }
    func updateNSView(_ view: Surface, context: Context) {}
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.stop() }

    final class Surface: NSView {
        let player = AVQueuePlayer()
        let looper: AVPlayerLooper
        private let movie = AVPlayerLayer()

        init(url: URL) {
            player.isMuted = true
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            super.init(frame: .zero)
            movie.player = player
            movie.videoGravity = .resizeAspectFill
            layer = movie
            wantsLayer = true
            player.play()
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func stop() {
            player.pause()
            looper.disableLooping()
            player.removeAllItems()
            movie.player = nil
        }
    }
}
