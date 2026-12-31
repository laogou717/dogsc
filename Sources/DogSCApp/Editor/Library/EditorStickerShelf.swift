import RecorderCore
import SwiftUI

/// Search and common annotations stay in reach while only the folder list
/// scrolls. Neither this view nor its tiles observe the playback clock.
struct EditorStickerShelf: View {
    @Bindable var state: StickerShelfState
    let command: (EditorShelfCommand) -> Void
    @Environment(\.libraryPageActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduce
    @FocusState private var searching: Bool

    private var motion: Animation? {
        reduce ? nil : .timingCurve(0.22, 0.8, 0.22, 1, duration: 0.215)
    }

    var body: some View {
        GeometryReader { geometry in
            let short = geometry.size.height < 650
            let rowHeight = max(44, min(55, floor((geometry.size.height - 225) / 9)))
            VStack(alignment: .leading, spacing: 0) {
                searchBar
                if let message = state.error ?? (state.library.unavailable ? EditorStickerLibrary.ImportIssue.damaged.errorDescription : nil) {
                    HStack {
                        Text(verbatim: message).font(EditorTypography.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 3)
                        if state.error != nil {
                            Button { state.error = nil } label: { AppLineIcon(kind: .close, size: 13) }
                                .buttonStyle(.editorToolbarPress).accessibilityLabel(appLocalized("关闭"))
                        }
                    }
                    .foregroundStyle(EditorTheme.bodyText).padding(.top, 9)
                }
                common(short: short, compact: geometry.size.height < 380)
                Rectangle().fill(EditorTheme.hairline).frame(height: 0.75)
                folders(rowHeight: rowHeight, tileHeight: short ? 49 : 55)
                    .padding(.top, short ? 11 : 13)
            }
            .padding(.horizontal, 12).padding(.top, 14)
        }
        .onChange(of: active) { _, isActive in if !isActive { searching = false } }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                let find = Button { searching = true } label: {
                    AppLineIcon(kind: .search, size: 15).frame(width: 17, height: 26)
                }
                .buttonStyle(.plain)
                .help(appLocalized("搜索贴图") + "  ⌘F")
                .accessibilityLabel(appLocalized("搜索贴图"))
                if active { find.keyboardShortcut("f", modifiers: .command) } else { find }
                TextField(appLocalized(state.favoritesOnly ? "搜索收藏" : "搜索贴图"), text: $state.query)
                    .textFieldStyle(.plain).font(EditorTypography.controlLabel)
                    .focused($searching)
                    .accessibilityIdentifier("editor.stickers.search")
                    .onExitCommand {
                        if state.query.isEmpty { searching = false } else { state.query = "" }
                    }
                if !state.query.isEmpty {
                    Button { state.query = "" } label: {
                        AppLineIcon(kind: .clear, size: 14).frame(width: 19, height: 25)
                    }.buttonStyle(.plain).accessibilityLabel(appLocalized("清除搜索"))
                }
            }
            .padding(.horizontal, 9).frame(height: 32)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(searching ? EditorTheme.accent : .clear, lineWidth: 1.25) }
            .contentShape(Rectangle())
            .onTapGesture { searching = true }
            Button { state.chooseImages() } label: {
                HStack(spacing: 5) {
                    if state.busy { ProgressView().controlSize(.small) }
                    else { AppLineIcon(kind: .photoAdd, size: 16) }
                    Text(appLocalized("导入")).font(EditorTypography.controlLabel).lineLimit(1)
                }
                .padding(.horizontal, 11).frame(height: 32)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.editorToolbarPress)
            .disabled(state.busy)
            .contextMenu {
                Button(appLocalized("导入贴图…")) { state.chooseImages() }
                Button(appLocalized("粘贴图片")) { state.paste() }
            }
            .help(appLocalized("导入到「我的贴图」"))
            .accessibilityIdentifier("editor.stickers.import")
        }
        .foregroundStyle(EditorTheme.primaryText)
    }

    private func common(short: Bool, compact: Bool) -> some View {
        let common = state.catalog.common
        return VStack(spacing: 9) {
            HStack {
                Text(appLocalized(state.favoritesOnly ? "我的收藏" : state.searching ? "搜索结果" : (compact || common.isEmpty) ? "分类" : "常用标注"))
                    .font(.appUI(size: 12, weight: .semibold)).foregroundStyle(EditorTheme.primaryText)
                Spacer(minLength: 3)
                Button {
                    searching = false
                    withAnimation(motion) {
                        state.favoritesOnly.toggle()
                        state.query = ""
                    }
                } label: {
                    HStack(spacing: 4) {
                        AppLineIcon(kind: state.favoritesOnly ? .chevronLeft : .star, size: 14)
                        Text(appLocalized(state.favoritesOnly ? "全部贴图" : "我的收藏"))
                            .font(.appUI(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(state.favoritesOnly ? EditorTheme.focus : EditorTheme.bodyText)
                    .padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityIdentifier("editor.stickers.favorites")
            }
            if !state.filtered && !compact && !common.isEmpty {
                HStack(spacing: 6) {
                    ForEach(common) { item in
                        tile(item, height: short ? 40 : 43, small: true)
                    }
                }
            }
        }
        .padding(.top, short ? 10 : 13)
        .padding(.bottom, short ? 11 : 15)
    }

    private func folders(rowHeight: CGFloat, tileHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                if state.filtered {
                    let items = state.results
                    if items.isEmpty {
                        empty(state.searching ? "没有匹配的贴图" : "暂无收藏",
                              hint: state.searching ? "试试其他名称或分类" : "点贴图上的星标即可收藏")
                    } else { grid(items, height: tileHeight) }
                } else {
                    VStack(spacing: 6) {
                        ForEach(state.catalog.sections) { section in
                            let open = state.expanded == section
                            VStack(spacing: 0) {
                                header(section, open: open, height: rowHeight)
                                    .id(section)
                                if open {
                                    contents(section, height: tileHeight)
                                        .padding(.top, 7).padding(.bottom, 5)
                                        .transition(.opacity)
                                }
                            }
                            .clipped()
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .id(state.filtered ? state.query + (state.favoritesOnly ? ":favorites" : ":search") : "folders")
            // A folder can be taller than the viewport. Target its header,
            // after the previous row has finished collapsing.
            .task(id: state.filtered ? nil : state.reveal) {
                guard !state.filtered, let section = state.expanded else { return }
                await Task.yield()
                guard !Task.isCancelled, state.expanded == section else { return }
                withAnimation(motion) { proxy.scrollTo(section, anchor: .top) }
            }
        }
    }

    private func header(_ section: StickerCollection, open: Bool, height: CGFloat) -> some View {
        EditorShelfFolder(name: section.name, open: open, height: height) {
            searching = false
            withAnimation(motion) {
                state.expanded = open ? nil : section
            } completion: {
                if state.expanded == section { state.reveal += 1 }
            }
        } sample: {
            StickerFolderSample(section: section, state: state)
        }
        .accessibilityIdentifier("editor.stickers.folder." + section.rawValue)
    }

    @ViewBuilder private func contents(_ section: StickerCollection, height: CGFloat) -> some View {
        let items = state.items(section)
        if section == .mine && items.isEmpty {
            VStack(spacing: 8) {
                empty("我的贴图", hint: "把图片拖到这里，所有项目都可以使用")
                HStack(spacing: 18) {
                    Button(appLocalized("选择图片")) { state.chooseImages() }
                    Button(appLocalized("粘贴图片")) { state.paste() }
                }
                .disabled(state.busy).buttonStyle(.editorToolbarPress)
                .foregroundStyle(EditorTheme.focus).font(EditorTypography.controlLabel)
            }
            .padding(.bottom, 13)
        } else {
            VStack(spacing: 7) {
                if section == .demo {
                    HStack(spacing: 6) {
                        effect(.blur, title: "柔化", icon: .regionBlur)
                        effect(.spotlight, title: "突出", icon: .spotlight)
                    }
                }
                if !items.isEmpty { grid(items, height: height) }
            }
        }
    }

    private func effect(_ style: MosaicEffectStyle, title: String, icon: AppLineIcon.Kind) -> some View {
        Button { command(.stickerEffect(style)) } label: {
            HStack(spacing: 5) {
                AppLineIcon(kind: icon, size: 15)
                Text(appLocalized(title)).font(EditorTypography.controlLabel)
            }
            .frame(maxWidth: .infinity).frame(height: 32)
            .foregroundStyle(EditorTheme.focus)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }

    private func empty(_ title: String, hint: String) -> some View {
        VStack(spacing: 6) {
            AppLineIcon(kind: state.favoritesOnly ? .star : state.searching ? .search : .photoAdd, size: 24)
                .foregroundStyle(EditorTheme.tertiaryText)
            Text(appLocalized(title)).font(EditorTypography.controlLabel)
            Text(appLocalized(hint)).font(EditorTypography.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(EditorTheme.secondaryText)
        .padding(.top, 18).padding(.bottom, 7).frame(maxWidth: .infinity)
    }

    private func grid(_ items: [StickerShelfItem], height: CGFloat) -> some View {
        let threeStyles = items.contains { $0.inkDesign != nil }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 16), spacing: 6),
                                        count: threeStyles ? 3 : 4), spacing: 6) {
            ForEach(items) { item in tile(item, height: item.inkDesign == nil ? height : height + 24) }
        }
        .padding(.bottom, 3)
    }

    private func tile(_ item: StickerShelfItem, height: CGFloat, small: Bool = false) -> some View {
        StickerTile(item: item, state: state, height: height, small: small) {
            searching = false
            command(.sticker(item.id))
        }
    }
}

private struct StickerTile: View {
    let item: StickerShelfItem
    let state: StickerShelfState
    let height: CGFloat
    let small: Bool
    let add: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    private var starred: Bool { state.library.isFavorite(item.id) }

    var body: some View {
        let favoriteTitle = appLocalized(starred ? "取消收藏" : "添加到收藏")
        let image = item.inkDesign == nil ? state.library.thumbnail(item) : nil
        let art = Group {
            if let design = item.inkDesign {
                InkArtworkPreview(design: design, width: item.width, hovering: hovered)
            } else if let image {
                if scheme == .dark, case let .symbol(symbol) = item.source, symbol.usesDarkInk {
                    Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(EditorTheme.primaryText)
                } else {
                    Image(nsImage: image).resizable().scaledToFit()
                }
            } else {
                AppLineIcon(kind: .warning, size: 18).foregroundStyle(EditorTheme.secondaryText)
            }
        }
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return GeometryReader { bounds in
            VStack(spacing: 0) {
                if case let .ink(_, style) = item.source {
                    art.frame(width: bounds.size.width * 0.84, height: height - (small ? 5 : 22))
                    if !small {
                        Text(appLocalized(style.name)).font(EditorTypography.caption)
                            .foregroundStyle(hovered ? EditorTheme.focus : EditorTheme.secondaryText)
                            .lineLimit(1).frame(height: 16).padding(.bottom, 4)
                    }
                } else {
                    art.frame(width: bounds.size.width * (small ? 0.62 : 0.64),
                              height: height * ([.mine, .fun].contains(item.collection) ? 0.76 : small ? 0.6 : 0.54))
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(hovered ? EditorTheme.selectionWash : EditorTheme.controlWell, in: shape)
                .overlay { if hovered { shape.strokeBorder(EditorTheme.accent, lineWidth: 1.25) } }
                .contentShape(Rectangle())
                .onTapGesture(perform: add)
                .onDrag { EditorMediaDrag.provider(for: .sticker(item.id)) } preview: {
                    if let design = item.inkDesign {
                        InkArtworkPreview(design: design, width: item.width, hovering: false)
                            .frame(width: 96, height: 70)
                    } else { art.frame(width: 70, height: 60) }
                }
                .contextMenu {
                    Button(appLocalized("添加到时间线"), action: add)
                    Button(favoriteTitle) { state.favorite(item) }
                    if item.collection == .mine {
                        Divider()
                        Button(appLocalized("从我的贴图移除")) { state.remove(item) }
                    }
                }
                .help(item.title + " · " + appLocalized("点按添加，或拖到画布、时间线"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("editor.stickers." + (small ? "common." : "item.") + item.id)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { add() }
                .accessibilityAction(named: Text(favoriteTitle)) { state.favorite(item) }
                .overlay(alignment: .topTrailing) {
                    if hovered || (starred && !small) {
                        Button { state.favorite(item) } label: {
                            AppLineIcon(kind: starred ? .starFilled : .star, size: 12)
                                .foregroundStyle(starred ? EditorTheme.focus : EditorTheme.bodyText)
                                .frame(width: 19, height: 19)
                                .background(EditorTheme.panelRaised, in: Circle())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.editorToolbarPress).padding(2)
                        .accessibilityLabel(favoriteTitle).help(favoriteTitle)
                    }
                }
        }
        .frame(maxWidth: .infinity).frame(height: height)
        .background(EditorShelfHoverArea(hovered: $hovered))
        .onDisappear { hovered = false }
    }
}

private struct StickerFolderSample: View {
    let section: StickerCollection
    let state: StickerShelfState

    var body: some View {
        let samples = state.items(section).prefix(3)
        HStack(spacing: 6) {
            if section == .demo && samples.isEmpty {
                AppLineIcon(kind: .regionBlur, size: 16)
                AppLineIcon(kind: .spotlight, size: 16)
            } else if section == .mine && samples.isEmpty {
                AppLineIcon(kind: .photoAdd, size: 19)
            } else {
                ForEach(samples) { item in
                    if let design = item.inkDesign {
                        InkArtworkPreview(design: design, width: item.width, hovering: false)
                            .frame(width: 31, height: 29)
                    } else if let image = state.library.thumbnail(item) {
                        Image(nsImage: image).resizable().scaledToFit().frame(width: 25, height: 26)
                    }
                }
            }
        }
        .foregroundStyle(EditorTheme.secondaryText)
    }
}
