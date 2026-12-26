import AppKit
import RecorderCore
import SwiftUI

/// Keeps the canvas background focused on four useful sources: the current
/// Mac's wallpapers, simple patterns, dynamic backgrounds, and custom media.
struct EditorBackgroundInspector: View {
    let editorStore: EditorStore
    @ObservedObject var systemWallpaperCatalog: SystemWallpaperCatalog
    let onChooseWallpaper: () async -> BackgroundSource?
    let onError: (String) -> Void
    var usesCompactLayout = false

    @State private var browsedTab: BackgroundPanelTab?
    private var selectedBackgroundTab: BackgroundPanelTab {
        browsedTab ?? Self.initialTab(for: editorStore.sceneEditingProject.canvas.backgroundSource)
    }
    @State private var backgroundSwapEdge: Edge = .trailing
    @State private var selectedSystemAssetID: String?
    @State private var selectedSystemVariantByGroup: [String: String] = [:]
    @State private var showsFullWallpaperGrid = true
    @State private var showsAllVideoGroups = false

    var body: some View {
        EditorInspectorSection("背景素材", icon: .image, showsTitle: false) {
            backgroundSourceNavigation
            AppPageSwap(id: selectedBackgroundTab, from: backgroundSwapEdge) {
                VStack(alignment: .leading, spacing: EditorInterfaceSpacing.controlGap) {
                    switch selectedBackgroundTab {
                    case .wallpaper: wallpaperLibraryGrid
                    case .pattern: patternGrid
                    case .dynamic: dynamicFlowGrid
                    case .image:
                        Button(action: chooseWallpaper) {
                            EditorSymbolLabel("选择图片或视频…", systemImage: "photo.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.editorQuiet)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onAppear {
            synchronizeBackgroundNavigation(with: editorStore.sceneEditingProject.canvas.backgroundSource)
        }
        .onChange(of: editorStore.sceneEditingProject.canvas.backgroundSource) { _, source in
            synchronizeBackgroundNavigation(with: source)
        }
    }

    private func showSource(_ next: BackgroundPanelTab) {
        if next != selectedBackgroundTab {
            backgroundSwapEdge = editorSwapEdge(from: selectedBackgroundTab, to: next, in: BackgroundPanelTab.allCases)
        }
        browsedTab = next
    }

    var backgroundSourceNavigation: some View {
        HStack(spacing: 8) {
            EditorSegmentedControl(
                options: BackgroundPanelTab.allCases,
                title: { $0.localizedLabel },
                icon: { $0.icon },
                selection: Binding(get: { selectedBackgroundTab }, set: showSource)
            )
            if usesCompactLayout {
                // Keep the tab targets fixed when the reload action fades away.
                let visible = selectedBackgroundTab == .wallpaper
                wallpaperReloadButton
                    .opacity(visible ? 1 : 0)
                    .animation(SpringMotion.fade, value: visible)
                    .disabled(!visible)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
            }
        }
    }

    var wallpaperReloadButton: some View {
        Button {
            Task { await systemWallpaperCatalog.refresh() }
        } label: {
            ZStack {
                EditorSymbol("arrow.clockwise", size: 14)
                    .opacity(usesCompactLayout && systemWallpaperCatalog.isLoading ? 0 : 1)
                if usesCompactLayout, systemWallpaperCatalog.isLoading {
                    ActivityRing(12)
                }
            }
            .frame(width: 14, height: 14)
        }
        .buttonStyle(.editorQuiet)
        .disabled(systemWallpaperCatalog.isLoading)
        .help("重新读取本机壁纸")
        .accessibilityLabel("重新读取本机壁纸")
    }

    var wallpaperLibraryGrid: some View {
        systemWallpaperSection
            .task {
                await systemWallpaperCatalog.loadIfNeeded()
                synchronizeSystemWallpaperSelection(
                    with: editorStore.sceneEditingProject.canvas.backgroundSource
                )
                await systemWallpaperCatalog.monitorChanges()
            }
            .onChange(of: systemWallpaperCatalog.assets) { _, _ in
                synchronizeSystemWallpaperSelection(
                    with: editorStore.sceneEditingProject.canvas.backgroundSource
                )
            }
    }

    @ViewBuilder
    var systemWallpaperSection: some View {
        HStack(spacing: 6) {
            Text("本机壁纸").font(EditorTypography.caption).foregroundStyle(EditorTheme.tertiaryText)
            Spacer()
            if systemWallpaperCatalog.isLoading {
                ActivityRing(12)
            }
            if !usesCompactLayout {
                Button {
                    Task { await systemWallpaperCatalog.refresh() }
                } label: {
                    EditorToolbarIconSurface(systemName: "arrow.clockwise")
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                .disabled(systemWallpaperCatalog.isLoading)
                .help("重新读取本机壁纸")
                .accessibilityLabel("重新读取本机壁纸")
            }
        }

        let current = systemWallpaperCatalog.currentDesktopGroup
        let groups = (current.map { [$0] } ?? []) + systemWallpaperCatalog.imageGroups.filter { $0.id != current?.id }
        if !groups.isEmpty { wallpaperAccordion(groups) }
        if let issue = systemWallpaperCatalog.currentDesktopIssue, current == nil {
            Text(appLocalized(issue)).font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
        }
        if systemWallpaperCatalog.hasAccessIssue {
            Text(appLocalized("部分壁纸无法读取，可在「自定」中手动选择文件。"))
                .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
        }
        let videos = systemWallpaperCatalog.videoGroups
        if !videos.isEmpty {
            HStack {
                Text("动态壁纸").font(EditorTypography.caption).foregroundStyle(EditorTheme.tertiaryText)
                Spacer()
                if videos.count > 12 {
                    Button(showsAllVideoGroups ? appLocalized("收起")
                            : String(format: appLocalized("查看全部 %d 组"), videos.count)) {
                        showsAllVideoGroups.toggle()
                    }
                    .buttonStyle(.editorGhost)
                }
            }
            .padding(.top, 6)
            systemGroupGrid(showsAllVideoGroups ? videos : leadingGroups(videos, limit: 12))
        }
        if !groups.isEmpty {
            HStack {
                Text("全部壁纸").font(EditorTypography.caption).foregroundStyle(EditorTheme.tertiaryText)
                Spacer()
                Button(showsFullWallpaperGrid ? "收起" : "展开") {
                    showsFullWallpaperGrid.toggle()
                }
                .buttonStyle(.editorGhost)
                .help(appLocalized(showsFullWallpaperGrid ? "收起全部壁纸" : "查看全部壁纸"))
            }
            .padding(.top, 6)
            if showsFullWallpaperGrid { systemGroupGrid(groups) }
        }
    }

    /// Keep a selected wallpaper in view even when the collection is collapsed.
    private func leadingGroups(_ groups: [SystemWallpaperGroup], limit: Int) -> [SystemWallpaperGroup] {
        guard groups.count > limit else { return groups }
        var leading = Array(groups.prefix(limit))
        if let selectedSystemAssetID, let selected = groups.dropFirst(limit).first(where: { group in
            group.assets.contains { $0.id == selectedSystemAssetID }
        }) { leading[limit - 1] = selected }
        return leading
    }

    func wallpaperAccordion(_ groups: [SystemWallpaperGroup]) -> some View {
        let strip = leadingGroups(groups, limit: 8)
        let selected = strip.first { group in group.assets.contains { $0.id == selectedSystemAssetID } }
        return EditorWallpaperAccordion(
            groups: strip,
            selectedGroupID: selected?.id,
            asset: { preferredAsset(for: $0) },
            title: { $0.isCurrentDesktop ? appLocalized("当前桌面") : localizedSystemWallpaperLabel($0.name) },
            onSelect: { group in
                if let asset = preferredAsset(for: group) { selectSystemAsset(asset, in: group) }
            }
        )
    }

    func systemGroupGrid(_ groups: [SystemWallpaperGroup]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 10) {
            ForEach(groups) { group in systemWallpaperGroupCard(group) }
        }
    }

    @ViewBuilder
    func systemWallpaperGroupCard(_ group: SystemWallpaperGroup) -> some View {
        if let asset = preferredAsset(for: group) {
            let isSelected = group.assets.contains { $0.id == selectedSystemAssetID }
            let displayName = group.isCurrentDesktop ? appLocalized("当前桌面") : localizedSystemWallpaperLabel(group.name)
            let variantName = localizedSystemWallpaperLabel(asset.variantName)
            VStack(spacing: 5) {
                Button { selectSystemAsset(asset, in: group) } label: {
                    Color.clear.aspectRatio(1, contentMode: .fit)
                        .overlay { SystemWallpaperThumbnail(asset: asset) }
                        .clipShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                                .strokeBorder(isSelected ? EditorTheme.selectionTint : EditorTheme.chrome(0.08), lineWidth: isSelected ? 2 : 1)
                        }
                        .overlay(alignment: .topTrailing) {
                            if isSelected {
                                EditorSymbol("checkmark", size: 10.5)
                                    .font(.appUI(size: 10, weight: .semibold))
                                    // The white media badge needs dark ink in both workspace themes.
                                    .foregroundStyle(.black.opacity(0.84))
                                    .frame(width: 17, height: 17).background(.white, in: Circle()).padding(5)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if asset.isVideo {
                                EditorSymbol("play.fill", size: 8)
                                    .foregroundStyle(.white).frame(width: 16, height: 16)
                                    .background(.black.opacity(0.45), in: Circle()).padding(4)
                            }
                        }
                }
                .buttonStyle(.editorThumbnail)
                .focusEffectDisabled()
                .help("\(displayName) · \(variantName)")
                .accessibilityLabel(String(format: appLocalized("%@，%@"), displayName, variantName))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                if group.assets.count > 1 {
                    EditorActionMenu(title: displayName, items: group.assets.map { variant in
                        .action(localizedSystemWallpaperLabel(variant.variantName), isOn: selectedSystemAssetID == variant.id) {
                            selectSystemAsset(variant, in: group)
                        }
                    }) {
                        HStack(spacing: 3) {
                            Text(displayName).lineLimit(1).truncationMode(.middle)
                            EditorSymbol("chevron.down", size: 10.5).font(.appUI(size: 10))
                        }.font(.appUI(size: 11)).foregroundStyle(EditorTheme.chrome(0.65))
                            .frame(maxWidth: .infinity).frame(height: 20)
                    }
                    .accessibilityLabel(String(format: appLocalized("%@ 版本，当前 %@"), displayName, variantName))
                } else {
                    Text(displayName).font(.appUI(size: 11)).foregroundStyle(EditorTheme.chrome(0.65))
                        .lineLimit(1).frame(height: 20)
                }
            }
            .animation(SpringMotion.interactive, value: isSelected)
        }
    }

    private func localizedSystemWallpaperLabel(_ label: String) -> String {
        // The catalog keeps stable descriptors for grouping and color matching.
        // Localize only the display components, including Current Desktop's
        // combined family and appearance label.
        label.components(separatedBy: " · ").map(appLocalized).joined(separator: " · ")
    }

    func preferredAsset(for group: SystemWallpaperGroup) -> SystemWallpaperAsset? {
        if let selectedSystemAssetID,
           let selected = group.assets.first(where: { $0.id == selectedSystemAssetID }) {
            return selected
        }
        if let id = selectedSystemVariantByGroup[group.id],
           let remembered = group.assets.first(where: { $0.id == id }) {
            return remembered
        }
        return group.preferredAsset
    }

    func selectSystemAsset(
        _ asset: SystemWallpaperAsset,
        in group: SystemWallpaperGroup
    ) {
        selectedSystemVariantByGroup[group.id] = asset.id
        selectedSystemAssetID = asset.id
        showSource(.wallpaper)
        var canvas = editorStore.sceneEditingProject.canvas
        canvas.backgroundSource = asset.isVideo
            ? .systemVideo(absolutePath: asset.url.path)
            : .systemImage(absolutePath: asset.url.path)
        performEditorCommand {
            try editorStore.replaceCanvas(
                with: canvas,
                actionName: asset.isVideo ? "选择屏保视频" : "选择系统壁纸"
            )
        }
    }

    func chooseWallpaper() {
        Task { @MainActor in
            guard let source = await onChooseWallpaper() else { return }
            selectedSystemAssetID = nil
            var canvas = editorStore.sceneEditingProject.canvas
            canvas.backgroundSource = source
            performEditorCommand {
                try editorStore.replaceCanvas(with: canvas, actionName: "选择自定义壁纸")
            }
        }
    }

    // Resolve the first tab before creating a page. Otherwise a project using
    // a pattern or a flow would briefly open and start monitoring wallpapers.
    private static func initialTab(for source: BackgroundSource) -> BackgroundPanelTab {
        switch source {
        case .pattern: .pattern
        case .dynamicFlow: .dynamic
        // Custom files live on the canvas. The browser stays available for replacements.
        case .projectImage, .projectVideo, .systemImage, .systemVideo: .wallpaper
        }
    }

    func synchronizeBackgroundNavigation(with source: BackgroundSource) {
        showSource(Self.initialTab(for: source))
        synchronizeSystemWallpaperSelection(with: source)
    }

    /// Loading the system catalog finishes after the wallpaper browser is
    /// already visible. At that point only restore the matching system asset;
    /// re-running the full navigation synchronizer would read the project's
    /// current background (for example `.dynamicFlow`) and bounce the user's
    /// freshly selected "壁纸" tab straight back to another tab.
    func synchronizeSystemWallpaperSelection(with source: BackgroundSource) {
        let absolutePath: String
        switch source {
        case let .systemImage(path), let .systemVideo(path):
            absolutePath = path
        default:
            selectedSystemAssetID = nil
            return
        }

        // A desktop shortcut and a particular variant can point to the same
        // original. Refreshing must not move a user's selection onto the shortcut.
        let target = systemWallpaperCatalog.asset(forPath: absolutePath)
        if let selectedSystemAssetID, let target,
           systemWallpaperCatalog.assets.contains(where: { $0.id == selectedSystemAssetID && $0.url == target.url }) {
            return
        }
        selectedSystemAssetID = target?.id
    }

    var patternGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 80, maximum: 110), spacing: 10)], spacing: 10) {
                ForEach(BackgroundPatternPreset.allCases) { preset in
                    let isSelected = editorStore.sceneEditingProject.canvas.backgroundSource == .pattern(preset)
                    Button {
                        var canvas = editorStore.sceneEditingProject.canvas
                        canvas.backgroundSource = .pattern(preset)
                        performEditorCommand {
                            try editorStore.replaceCanvas(with: canvas, actionName: "选择纹理网格")
                        }
                    } label: {
                        PatternMiniatureView(preset: preset)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .bottomLeading) {
                                Text(appLocalized(preset.displayName))
                                    .font(.appUI(size: 11, weight: .medium))
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.7)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.mark, style: .continuous))
                                    .padding(6)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        isSelected ? EditorTheme.selectionTint : EditorTheme.chrome(0.12),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                            )
                    }
                    .buttonStyle(.editorThumbnail)
                    .accessibilityLabel(appLocalized(preset.displayName))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            patternControlSliders
        }
    }

    var dynamicFlowGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 80, maximum: 110), spacing: 10)], spacing: 10) {
                ForEach(DynamicBackgroundPreset.allCases) { preset in
                    let isSelected = editorStore.sceneEditingProject.canvas.backgroundSource == .dynamicFlow(preset)
                    Button {
                        var canvas = editorStore.sceneEditingProject.canvas
                        canvas.backgroundSource = .dynamicFlow(preset)
                        performEditorCommand {
                            try editorStore.replaceCanvas(with: canvas, actionName: "选择动态背景")
                        }
                    } label: {
                        DynamicFlowMiniatureView(preset: preset)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .bottomLeading) {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(Color.white)
                                        .frame(width: 5, height: 5)
                                    Text(appLocalized(preset.displayName))
                                        .font(.appUI(size: 12, weight: .medium))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.mark, style: .continuous))
                                .padding(6)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(
                                        isSelected ? EditorTheme.selectionTint : EditorTheme.chrome(0.12),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                            )
                    }
                    .buttonStyle(.editorThumbnail)
                    .accessibilityLabel(appLocalized(preset.displayName))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            patternControlSliders
        }
    }

    private var patternScaleBinding: Binding<Double> {
        editorCanvasBinding(
            store: editorStore,
            keyPath: \.patternScale,
            actionName: "调整图案大小",
            onError: onError
        )
    }

    private var patternOpacityBinding: Binding<Double> {
        editorCanvasBinding(
            store: editorStore,
            keyPath: \.patternOpacity,
            actionName: "调整图案不透明度",
            onError: onError
        )
    }

    private var patternControlSliders: some View {
        VStack(spacing: 8) {
            EditorTransactionalSliderRow(
                editorStore: editorStore,
                title: "图案大小",
                value: patternScaleBinding,
                range: 0.5...5.0,
                resetValue: CanvasStyle().patternScale,
                commandScope: .canvas,
                format: .multiplier,
                onError: onError
            )

            EditorTransactionalSliderRow(
                editorStore: editorStore,
                title: "不透明度",
                value: patternOpacityBinding,
                range: 0.0...1.0,
                resetValue: CanvasStyle().patternOpacity,
                commandScope: .canvas,
                format: .percent,
                onError: onError
            )
        }
        .padding(.top, 6)
    }


    private func performEditorCommand(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            onError(error.localizedDescription)
        }
    }

}

struct PatternMiniatureView: View {
    let preset: BackgroundPatternPreset

    var body: some View {
        ZStack {
            switch preset {
            case .obsidianGrid:
                Color(white: 0.06)
                Canvas { context, size in
                    var path = Path()
                    let step: CGFloat = 12
                    for x in stride(from: CGFloat(0), through: size.width, by: step) {
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: CGFloat(0), through: size.height, by: step) {
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(path, with: .color(Color(white: 0.24)), lineWidth: 0.75)
                }
            case .engineeringWhiteGrid:
                Color(white: 0.97)
                Canvas { context, size in
                    var path = Path()
                    let step: CGFloat = 12
                    for x in stride(from: CGFloat(0), through: size.width, by: step) {
                        path.move(to: CGPoint(x: x, y: 0))
                        path.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: CGFloat(0), through: size.height, by: step) {
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(path, with: .color(Color(white: 0.79)), lineWidth: 0.75)
                }
            case .midnightDots:
                Color(white: 0.065)
                Canvas { context, size in
                    let step: CGFloat = 10
                    for x in stride(from: step / 2, through: size.width, by: step) {
                        for y in stride(from: step / 2, through: size.height, by: step) {
                            let dotRect = CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
                            context.fill(Path(ellipseIn: dotRect), with: .color(Color(red: 0.76, green: 0.68, blue: 0.54)))
                        }
                    }
                }
            case .architecturalDots:
                Color(white: 0.975)
                Canvas { context, size in
                    let step: CGFloat = 10
                    for x in stride(from: step / 2, through: size.width, by: step) {
                        for y in stride(from: step / 2, through: size.height, by: step) {
                            let dotRect = CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
                            context.fill(Path(ellipseIn: dotRect), with: .color(Color(white: 0.58)))
                        }
                    }
                }
            case .isometricMesh:
                Color(white: 0.075)
                Canvas { context, size in
                    var path = Path()
                    let step: CGFloat = 14
                    for offset in stride(from: -size.height, through: size.width + size.height, by: step) {
                        path.move(to: CGPoint(x: offset, y: 0))
                        path.addLine(to: CGPoint(x: offset + size.height, y: size.height))
                        path.move(to: CGPoint(x: offset, y: size.height))
                        path.addLine(to: CGPoint(x: offset + size.height, y: 0))
                    }
                    context.stroke(path, with: .color(Color(red: 0.31, green: 0.29, blue: 0.26)), lineWidth: 0.75)
                }
            }
        }
    }
}

struct DynamicFlowMiniatureView: View {
    let preset: DynamicBackgroundPreset
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.editorIsActive) private var isEditorActive
    @State private var isHovered = false
    @State private var isAnimating = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reducesMotion || !isEditorActive || !isAnimating)) { timeline in
            let time = reducesMotion || !isEditorActive || !isAnimating ? 0 : timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                switch preset {
                case .cyberDriftGrid:
                    RadialGradient(
                        colors: [
                            Color(red: 0.28, green: 0.20, blue: 0.11),
                            Color(white: 0.045),
                        ],
                        center: UnitPoint(
                            x: 0.5 + 0.12 * sin(time * 0.35),
                            y: 0.5 + 0.12 * cos(time * 0.35)
                        ),
                        startRadius: 4,
                        endRadius: 50
                    )
                    movingGrid(time: time)
                case .starfieldDots:
                    Color(white: 0.055)
                    movingDots(time: time)
                case .auroraFluid:
                    fluidClouds(time: time)
                }
            }
        }
        .onHover { isHovered = $0 }
        .task(id: "\(isHovered):\(isEditorActive)") {
            isAnimating = isHovered && isEditorActive && !reducesMotion
            guard isAnimating else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            isAnimating = false
        }
    }

    private func fluidClouds(time: TimeInterval) -> some View {
        GeometryReader { proxy in
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.025, green: 0.085, blue: 0.20),
                        Color(red: 0.015, green: 0.028, blue: 0.075),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                fluidBlob(
                    color: Color(red: 0.08, green: 0.42, blue: 0.96),
                    size: proxy.size.width * 0.92,
                    x: proxy.size.width * (0.28 + 0.16 * cos(time * 0.19)),
                    y: proxy.size.height * (0.32 + 0.18 * sin(time * 0.27))
                )
                fluidBlob(
                    color: Color(red: 0.08, green: 0.83, blue: 0.96),
                    size: proxy.size.width * 0.70,
                    x: proxy.size.width * (0.72 + 0.13 * sin(time * 0.14)),
                    y: proxy.size.height * (0.68 + 0.16 * cos(time * 0.22))
                )
                fluidBlob(
                    color: Color.white,
                    size: proxy.size.width * 0.48,
                    x: proxy.size.width * (0.52 + 0.17 * cos(time * 0.11 + 1.4)),
                    y: proxy.size.height * (0.45 + 0.14 * sin(time * 0.17 + 1.4))
                )
            }
            .clipped()
        }
    }

    private func fluidBlob(
        color: Color,
        size: CGFloat,
        x: CGFloat,
        y: CGFloat
    ) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [color.opacity(0.86), color.opacity(0)],
                    center: .center,
                    startRadius: 0,
                    endRadius: size / 2
                )
            )
            .frame(width: size, height: size)
            .position(x: x, y: y)
            .blendMode(.screen)
    }

    private func movingGrid(time: TimeInterval) -> some View {
        Canvas { context, size in
            var path = Path()
            let step: CGFloat = 18
            let xPhase = CGFloat((time * 1.8).truncatingRemainder(dividingBy: step))
            let yPhase = CGFloat((time * 1.2).truncatingRemainder(dividingBy: step))
            for x in stride(from: -step + xPhase, through: size.width + step, by: step) {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: -step + yPhase, through: size.height + step, by: step) {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(
                path,
                with: .color(Color(red: 0.72, green: 0.62, blue: 0.46).opacity(0.55)),
                lineWidth: 0.75
            )
        }
    }

    private func movingDots(time: TimeInterval) -> some View {
        Canvas { context, size in
            let step: CGFloat = 15
            let xPhase = CGFloat((time * 1.1).truncatingRemainder(dividingBy: step))
            let yPhase = CGFloat((time * 0.7).truncatingRemainder(dividingBy: step))
            for x in stride(from: -step / 2 + xPhase, through: size.width + step, by: step) {
                for y in stride(from: -step / 2 + yPhase, through: size.height + step, by: step) {
                    let dotRect = CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
                    context.fill(
                        Path(ellipseIn: dotRect),
                        with: .color(Color(red: 0.78, green: 0.69, blue: 0.54).opacity(0.82))
                    )
                }
            }
        }
    }
}
