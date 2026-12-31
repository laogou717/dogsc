import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

struct TitleTemplateShelf: View {
    let store: EditorStore
    let columns: Int
    var fileDropTargeted = false
    let command: (EditorShelfCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                action("新建模板", .plus) { store.presentTitle(.blank()) }
                action("AI 制作", .sparkle) { store.requestAITitle() }
                action("导入", .download, highlighted: fileDropTargeted) { store.importTitleTemplate() }
            }
            if store.canSaveTitle(store.selectedTitleItems) {
                Button {
                    store.saveTitleSelection(store.selectedTitleItems)
                } label: {
                    HStack {
                        AppLineIcon(kind: .layers, size: 14)
                        Text(appLocalized("将时间线选区存为模板"))
                        Spacer(minLength: 2)
                        AppLineIcon(kind: .chevron, size: 13)
                    }.frame(height: 30).padding(.horizontal, 8).contentShape(Rectangle())
                }.buttonStyle(.editorToolbarPress).foregroundStyle(EditorTheme.focus)
            }
            if store.titleLibrary.unreadable {
                Text(appLocalized("部分模板无法读取，已保留原文件。"))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            if store.titleLibrary.entries.isEmpty {
                Text(appLocalized("将鼠标移到下方的动态标题，点铅笔就能从已有样式开始。"))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .font(EditorTypography.helper).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).padding(.vertical, 3)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                    ForEach(store.titleLibrary.entries) { entry in
                        TitleTemplateTile(store: store, entry: entry, command: command)
                            .id(entry.digest)
                    }
                }
            }
        }
        .font(EditorTypography.controlLabel)
        .padding(.top, 8).padding(.bottom, 6)
    }

    private func action(_ title: String, _ icon: AppLineIcon.Kind, highlighted: Bool = false,
                        run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 5) {
                AppLineIcon(kind: icon, size: 15)
                Text(appLocalized(title)).lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity).frame(height: 32)
            .foregroundStyle(highlighted ? EditorTheme.focus : EditorTheme.primaryText)
            .background(highlighted ? EditorTheme.selectionWash : EditorTheme.controlWell,
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
            .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }
}

private struct TitleTemplateTile: View {
    let store: EditorStore
    let entry: TitleTemplateLibrary.Entry
    let command: (EditorShelfCommand) -> Void
    @Environment(\.libraryPageActive) private var active
    @Environment(\.editorIsActive) private var editorActive
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var hover = false

    private func place(_ main: Bool? = nil) { command(.titleTemplate(entry.id, entry.digest, onMain: main)) }

    private var actions: [RecorderMenuItem] {
        var items: [RecorderMenuItem] = [
            .action(entry.header.primary ? "插入到主轨" : "叠加到画面") { place() }
        ]
        if entry.header.singleDesign {
            items.append(.action(entry.header.primary ? "叠加到画面" : "插入到主轨") { place(!entry.header.primary) })
        }
        items.append(.separator)
        items.append(.action(entry.header.singleDesign ? "编辑模板…" : "查看组合与改名…") { store.openTitle(entry) })
        items.append(.action("另存为新模板…") { store.openTitle(entry, asCopy: true) })
        if entry.header.singleDesign {
            items.append(.action("让 AI 改编…") { store.requestAITitle(entry) })
        }
        items.append(.action("导出模板…") { store.exportTitleTemplate(entry) })
        items.append(.separator)
        items.append(.action("移到废纸篓") { store.removeTitleTemplate(entry) })
        return items
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let play = hover && active && editorActive && !reduce && !SpringMotion.reducesMotion
        VStack(spacing: 0) {
            Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                .overlay { TitleTemplateThumbnail(library: store.titleLibrary, entry: entry, playing: play) }
                .overlay(alignment: .bottomTrailing) {
                    Text(entry.header.duration.formatted(.number.precision(.fractionLength(0...2))) + "s")
                        .font(EditorTypography.caption.monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 4)).padding(5)
                        .allowsHitTesting(false)
                }.clipped()
            HStack(spacing: 4) {
                AppLineIcon(kind: entry.header.count > 1 ? .layers : entry.header.primary ? .film : .text, size: 13)
                Text(verbatim: entry.name).font(EditorTypography.caption).lineLimit(1)
                Spacer(minLength: 0)
                Color.clear.frame(width: 24, height: 24).allowsHitTesting(false)
            }
            .foregroundStyle(hover ? EditorTheme.focus : EditorTheme.primaryText)
            .padding(.leading, 7).padding(.trailing, 3).frame(height: 28)
        }
        .background(hover ? EditorTheme.selectionWash : EditorTheme.cardFill)
        .clipShape(shape)
        .overlay { shape.strokeBorder(hover ? EditorTheme.focus : Color.clear, lineWidth: 1.25).allowsHitTesting(false) }
        .contentShape(shape)
        .onTapGesture { place() }
        .onDrag {
            hover = false
            return EditorMediaDrag.provider(for: .titleTemplate(entry.id, entry.digest))
        } preview: {
            TitleTemplateThumbnail(library: store.titleLibrary, entry: entry).frame(width: 144, height: 81)
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .contextMenu {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, item in
                if let handler = item.handler { Button(item.title, action: handler) }
                else { Divider() }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            EditorActionMenu(title: "模板选项", items: self.actions) {
                AppLineIcon(kind: .ellipsis, size: 15)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }.padding(.trailing, 2).padding(.bottom, 1)
        }
        .background(EditorShelfHoverArea(hovered: $hover))
        .onChange(of: active) { _, shown in if !shown { hover = false } }
        .onDisappear { hover = false }
        .help(entry.name + " · " + appLocalized(entry.header.primary ? "插入到主轨" : "叠加到画面"))
        .accessibilityIdentifier("editor.titles.template." + entry.id.uuidString)
        .accessibilityAction { place() }
    }
}

extension EditorStore {
    func revealTitle(_ entry: TitleTemplateLibrary.Entry) {
        libraryPage = .titles
        revealTitleTemplate = entry.id
    }

    func importTitleTemplate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: TitleTemplate.fileExtension) ?? .data]
        panel.message = appLocalized("选择 DogSC 标题模板（.dogsctitle）")
        guard panel.runModal() == .OK else { return }
        importTitleTemplates(panel.urls)
    }

    /// The picker and Finder share one trust boundary. Process files in order
    /// so a batch never presents two trust dialogs or decodes all media at once.
    func importTitleTemplates(_ urls: [URL]) {
        Task {
            var latest: TitleTemplateLibrary.Entry?
            var failures: [String] = []
            for url in urls {
                do {
                    let (header, value) = try await Task.detached(priority: .userInitiated) {
                        try TitleTemplateLibrary.read(url)
                    }.value
                    if header.scripts {
                        let response = await AppDialogPresenter.response(to: .init(
                            title: "导入含脚本的模板？", message: "此模板包含自定义网页动效。预览和使用时会运行其中的脚本，请只导入信任来源的文件。",
                            symbol: "exclamationmark.triangle", itemTitle: header.name, actions: [
                                .init(id: "cancel", title: "取消", role: .cancel),
                                .init(id: "confirm", title: "信任并导入", role: .secondary)
                            ]))
                        guard response.actionID == "confirm" else { continue }
                    }
                    latest = try await titleLibrary.save(value)
                } catch {
                    failures.append(url.lastPathComponent + " · " + appErrorDescription(error))
                }
            }
            if let latest { revealTitle(latest) }
            if !failures.isEmpty { reportError?(failures.joined(separator: "\n")) }
        }
    }

    func exportTitleTemplate(_ entry: TitleTemplateLibrary.Entry) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: TitleTemplate.fileExtension) ?? .data]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = entry.name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-") + "." + TitleTemplate.fileExtension
        panel.message = appLocalized("文件包含模板中的自选图片、动效和音效。分享前请检查内容。")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await titleLibrary.export(entry, to: url) }
            catch { reportError?(appErrorDescription(error)) }
        }
    }

    func removeTitleTemplate(_ entry: TitleTemplateLibrary.Entry) {
        Task {
            let choice = await AppDialogPresenter.response(to: .init(
                title: "将模板移到废纸篓？", message: "已添加到项目的标题会保留。清空废纸篓前可恢复模板文件。",
                symbol: "trash", itemTitle: entry.name, actions: [
                    .init(id: "cancel", title: "取消", role: .cancel),
                    .init(id: "delete", title: "移到废纸篓", role: .destructive)
                ]))
            guard choice.actionID == "delete" else { return }
            do { try titleLibrary.remove(entry) }
            catch { reportError?(appErrorDescription(error)) }
        }
    }

    func requestAITitle(_ entry: TitleTemplateLibrary.Entry? = nil) {
        let chat = AgentChatModel.shared
        guard chat.provider != nil else { libraryPage = .ai; return }
        Task {
            let choice = await AppDialogPresenter.response(to: .init(
                title: entry == nil ? "用 AI 制作标题" : "用 AI 另做一版",
                message: "描述想要的文字、画面和动效。助手会将新模板存入「我的模板」，供你预览后使用。",
                symbol: "sparkles", itemTitle: entry?.name, input: "",
                inputPlaceholder: "例如，深蓝背景，白字逐字出现，配一声轻响", actions: [
                    .init(id: "cancel", title: "取消", role: .cancel),
                    .init(id: "send", title: "发送给助手", role: .primary, requiresInput: true)
                ]))
            guard choice.actionID == "send", !choice.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            guard chat.provider != nil, !chat.isStopping else {
                reportError?(appLocalized("助手暂不可用，请稍后再试。"))
                return
            }
            var instruction = appLocalized("请用 title_create 创建一个可编辑的标题模板，保存到「我的模板」。只创建新模板，保留现有模板和时间线。")
            if let entry {
                instruction += "\n" + appLocalized("先用 title_read 读取参考模板，再以它为基础另做一版。") +
                    " id=" + entry.id.uuidString + " digest=" + entry.digest
            }
            libraryPage = .ai
            chat.send(instruction + "\n" + choice.input, includePendingAttachments: false)
        }
    }
}
