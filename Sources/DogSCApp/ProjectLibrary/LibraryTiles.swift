import SwiftUI
import RecorderCore

struct LibraryFolderTile: View {
    let folder: ProjectFolder
    let sample: LibraryProject?
    let count: Int
    let compact: Bool
    let selected: Bool
    let open: () -> Void
    let edit: () -> Void
    let remove: () -> Void
    let drag: LibraryProjectDrag
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    private var receiving: Bool { drag.target == folder.id }

    var body: some View {
        let label = Text(verbatim: folder.name).lineLimit(1)
        let icon = ProjectFolderIcon(folder: folder, width: compact ? 39 : 152, raised: hovered || receiving, project: sample)
            .scaleEffect(receiving && !reduceMotion ? 1.055 : 1)
        Button(action: open) {
            if compact {
                HStack(spacing: 9) {
                    icon
                    label
                    Spacer(minLength: 1)
                    Text(verbatim: "\(count)").font(.appUI(size: 11)).foregroundStyle(EditorTheme.secondaryText)
                }.foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
                    .padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 50)
                    .background(selected || receiving ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .padding(.horizontal, 11).padding(.vertical, 2).contentShape(Rectangle())
            } else {
                VStack(spacing: 6) {
                    icon
                    label.font(.appUI(size: 14, weight: .semibold))
                    Text(String(format: appLocalized("%ld 个项目"), count))
                        .font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                }.frame(width: 202).padding(.vertical, 5).contentShape(Rectangle())
                    .background(receiving ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .contentShape(Rectangle())
        .overlay {
            if receiving {
                RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous)
                    .strokeBorder(EditorTheme.focus, lineWidth: 1.5).padding(.horizontal, compact ? 11 : 0)
                    .padding(.vertical, compact ? 2 : 0).allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : SpringMotion.snappy, value: receiving)
        .overlay(alignment: .topTrailing) {
            if hovered && !compact && drag.item == nil {
                Button(action: edit) {
                    AppLineIcon(kind: .pencil, size: 16).padding(4).background(EditorTheme.controlWell, in: Circle())
                }.help(appLocalized("编辑文件夹"))
            }
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button(appLocalized("打开"), action: open)
            Button(appLocalized("编辑文件夹"), action: edit)
            Divider()
            Button(appLocalized("移除文件夹"), role: .destructive, action: remove)
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: LibraryFolderFrames.self, value: [
                    folder.id: proxy.frame(in: .named(LibraryProjectDrag.space))
                ])
            }
        }
    }
}

struct LibraryTile: View {
    let item: LibraryProject
    let grid: Bool
    let expanded: Bool
    let expand: () -> Void
    @ObservedObject var index: ProjectLibraryIndex
    let drag: LibraryProjectDrag
    let selection: LibrarySelection
    let openProject: (URL) -> Void
    let move: (Set<String>, UUID?) -> Void
    private var selected: Bool { selection.ids.contains(item.id) }
    @GestureState private var dragging = false
    @State private var trace: ProjectTrace?
    @State private var image: CGImage?
    @State private var failure: String?
    @State private var hovering = false
    private var details: ProjectLibraryIndex.Details { index.details(item.url) }
    private var position: Double {
        guard let trace else { return 0 }
        return min(trace.duration, index.position(item.url, created: trace.created))
    }
    private var folder: String? { index.folders.first(where: { $0.id == details.folder })?.name }
    private func pick() {
        guard !dragging, !drag.isDragging else { return }
        if selection.clickCount == 2 && selection.modifiers.intersection([.command, .shift]).isEmpty { open() }
        else { selection.select(item.id, modifiers: selection.modifiers) }
    }

    private func open() {
        guard !dragging, !drag.isDragging else { return }
        openProject(item.url)
    }

    var body: some View {
        Group {
            if grid { card } else { row }
        }
        .background {
            Button(action: pick) { Color.clear.contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityHidden(true)
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: LibraryItemFrames.self, value: [
                    item.id: proxy.frame(in: .named(LibrarySelection.space))
                ])
            }
        }
        .overlay {
            if selected {
                let shape = RoundedRectangle(cornerRadius: grid ? 12 : 11, style: .continuous)
                shape.fill(EditorTheme.selectionWash.opacity(0.55))
                    .overlay(shape.strokeBorder(EditorTheme.focus, lineWidth: 1.5))
                    .padding(.horizontal, grid ? -5 : 0).padding(.vertical, grid ? -5 : 2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction { open() }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
        // A drag keeps the group intact, even when starting on the trace.
        // A short click still activates the underlying control.
        .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(LibraryProjectDrag.space))
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { drag.update(item, image: image, selection: selection, at: $0.location) }
            .onEnded { drag.finish(at: $0.location, move: move) })
        .onChange(of: dragging) { _, active in if !active { drag.reset() } }
        .task(id: item.modified) {
            do {
                let info = try await ProjectTrace.load(item.url)
                try Task.checkCancellation()
                trace = info
                image = await info.frame(at: min(position, max(0, info.duration - 0.05)))
            } catch is CancellationError {} catch { failure = appErrorDescription(error) }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: pick) { cover.aspectRatio(16/9, contentMode: .fit) }
            HStack { title; Spacer(minLength: 0); more }
            HStack {
                metadata
                Spacer(minLength: 1)
                if position > 0 { Text(verbatim: ProjectTrace.clock(position)).monospacedDigit() }
            }.font(.appUI(size: 11.5)).foregroundStyle(EditorTheme.secondaryText)
            trajectory.frame(height: 18)
        }
    }

    private var row: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                Button(action: pick) { cover.frame(width: expanded ? 104 : 82, height: expanded ? 59 : 46) }
                VStack(alignment: .leading, spacing: 6) {
                    title
                    metadata
                }.frame(width: expanded ? nil : 169, alignment: .leading)
                if expanded { Spacer(minLength: 2) } else { trajectory.frame(maxWidth: .infinity) }
                Button(action: open) {
                    if expanded { LibraryLabel(appLocalized("继续剪辑"), .arrowRight).libraryPrimary() }
                    else {
                        Text(verbatim: position > 0
                            ? String(format: appLocalized("从 %@ 继续"), ProjectTrace.clock(position))
                            : appLocalized(trace?.empty == true ? "导入素材" : "继续剪辑"))
                        .lineLimit(1).font(.appUI(size: 12, weight: .medium)).monospacedDigit()
                        .frame(width: 109, height: 31).foregroundStyle(EditorTheme.focus)
                        .background(hovering ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                more
                if expanded { Button(action: expand) { AppLineIcon(kind: .chevronUp, size: 16) }.help(appLocalized("收起轨迹")) }
            }
            if expanded { trajectory }
        }
        .padding(.horizontal, expanded ? 16 : 8).padding(.vertical, 14)
        .background(expanded || hovering ? EditorTheme.cardFill : .clear, in: RoundedRectangle(cornerRadius: 13))
        .overlay(alignment: .bottom) { if !expanded && !selected { Divider().padding(.leading, 103) } }
    }

    private var cover: some View {
        Color.clear.overlay {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
            else { AppLineIcon(kind: trace?.empty == true ? .importCard : .opening, size: grid ? 26 : 18).foregroundStyle(EditorTheme.secondaryText) }
        }.background(EditorTheme.controlWell)
        .overlay(alignment: .bottomTrailing) {
            if let trace, trace.duration > 0 {
                Text(verbatim: ProjectTrace.clock(trace.duration)).monospacedDigit().font(.appUI(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white).padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4)).padding(4)
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel(item.title)
    }

    private var title: some View {
        HStack(spacing: 6) {
            Button(action: pick) { Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                .font(.appUI(size: expanded ? 16 : 13.5, weight: .semibold)) }
            if details.favorite || hovering {
                Button { index.toggleFavorite(item.url) } label: {
                    AppLineIcon(kind: details.favorite ? .starFilled : .star, size: 16).foregroundStyle(EditorTheme.focus)
                }.help(appLocalized(details.favorite ? "取消收藏" : "收藏"))
            }
        }
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            if let failure { Text(appLocalized("无法读取项目")).help(failure).foregroundStyle(EditorTheme.destructiveText) }
            else {
                if trace?.empty == true { Text(appLocalized("空项目")) }
                else { Text(item.modified, style: .relative) }
                if let folder {
                    AppLineIcon(kind: .folder, size: 13)
                    Text(verbatim: folder).truncationMode(.middle)
                }
                if expanded, let trace { Text(verbatim: "·  \(trace.fps) fps") }
            }
        }.lineLimit(1).font(.appUI(size: 11.5)).foregroundStyle(EditorTheme.secondaryText)
    }

    @ViewBuilder private var trajectory: some View {
        if let trace, trace.duration > 0 {
            Button(action: expand) {
                LibraryTraceView(trace: trace, position: position, expanded: expanded, miniature: grid)
                    .contentShape(Rectangle())
            }.help(appLocalized(expanded ? "收起轨迹" : "展开剪辑轨迹"))
        } else { Color.clear.frame(height: 12) }
    }

    private var more: some View {
        Menu { actions } label: {
            if let icon = EditorSymbolImage.image(.ellipsis, size: 17) { Image(nsImage: icon) }
        }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(EditorTheme.secondaryText).accessibilityLabel(appLocalized("更多"))
    }

    @ViewBuilder private var actions: some View {
        Button(appLocalized("打开项目"), action: open)
        Button(appLocalized(details.favorite ? "取消收藏" : "收藏")) { index.toggleFavorite(item.url) }
        Menu(appLocalized("移到文件夹")) {
            ForEach(index.folders) { folder in
                Button { move(selection.targets(for: item.id), folder.id) } label: {
                    Label { Text(verbatim: folder.name) } icon: {
                        if let icon = EditorSymbolImage.image(folder.id == details.folder && selection.targets(for: item.id).count == 1 ? .check : .folder, size: 16) {
                            Image(nsImage: icon)
                        }
                    }
                }
            }
            if details.folder != nil || selection.targets(for: item.id).count > 1 {
                Button(appLocalized("移出文件夹")) { move(selection.targets(for: item.id), nil) }
            }
        }.disabled(index.folders.isEmpty)
        Divider()
        Button(appLocalized("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
    }
}
