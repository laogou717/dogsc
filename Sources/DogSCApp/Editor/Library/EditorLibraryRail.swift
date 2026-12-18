import SwiftUI

/// Keep a single moving highlight behind the buttons. Its background and
/// leading tick share the same geometry, including during rapid reversals.
struct EditorLibraryRail: View {
    typealias Page = EditorLibraryPanel.Page
    static let width: CGFloat = 60
    var selected: Page?
    let onOpen: (Page) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: Page?

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { size in
                let compact = size.size.height < 380
                let interval: CGFloat = compact ? 4 : 8
                let available = size.size.height - 18 - interval * CGFloat(Page.allCases.count - 1)
                let cell = min(55, max(30, (available / CGFloat(Page.allCases.count)).rounded(.down)))
                ScrollView(.vertical) {
                    VStack(spacing: interval) {
                        ForEach(Page.allCases) { page in
                            item(page, compact: compact, showsLabel: cell >= (compact ? 35 : 39))
                                .frame(width: Self.width, height: cell)
                        }
                    }
                    .appSelectionIndicator(selected) {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(EditorTheme.focus.opacity(scheme == .dark ? 0.123 : 0.081))
                            .overlay(alignment: .leading) {
                                Capsule().fill(EditorTheme.focus)
                                    .frame(width: 2.5, height: 17)
                                    .offset(x: -4)
                            }
                    }
                    .padding(.vertical, 9)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
            }
            EditorShelfUtilities()
        }
        .frame(width: Self.width)
        .background(EditorTheme.panelRaised)
    }

    private func item(_ page: Page, compact: Bool, showsLabel: Bool) -> some View {
        let active = page == selected
        let hot = hovered == page
        return Button { onOpen(page) } label: {
            VStack(spacing: compact ? 2 : 4) {
                EditorShelfSymbol(shelf: page, amount: active ? 1 : 0)
                    .stroke(style: StrokeStyle(lineWidth: active ? 1.8 : 1.55, lineCap: .round, lineJoin: .round))
                    .frame(width: compact ? 18 : 21, height: compact ? 18 : 21)
                    .animation(reduceMotion ? nil : SpringMotion.snappy, value: active)
                if showsLabel {
                    Text(page.title)
                        .font(.appUI(size: 10.5, weight: active ? .semibold : .medium))
                        .minimumScaleFactor(0.78).lineLimit(1)
                }
            }
            .foregroundStyle(active ? EditorTheme.focus : EditorTheme.bodyText)
            .animation(reduceMotion ? nil : SpringMotion.fade, value: active)
            .frame(width: 46)
            .frame(maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(EditorTheme.controlWell)
                    .opacity(hot && !active ? 1 : 0)
                    .animation(reduceMotion ? nil : SpringMotion.contact, value: hot && !active)
            }
            .appSelectionAnchor(active)
            .frame(width: Self.width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(active ? appLocalized("收起") : page.title)
        .accessibilityLabel(page.title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("editor.library." + page.rawValue)
        .onHover { inside in
            if inside { hovered = page } else if hovered == page { hovered = nil }
        }
    }
}

/// Keep progress updates local to the footer, independent of shelf selection.
private struct EditorShelfUtilities: View {
    @ObservedObject private var dialog = AppUpdateController.shared.updateDialog

    private var showsUpdate: Bool {
        dialog.page.showInSidebar || dialog.page.showsProgress ||
            (AppUpdateController.shared.canPreview && dialog.page.title.isEmpty)
    }

    private var updateHint: String {
        if dialog.page.title.isEmpty { return appLocalized("演示下载更新") }
        return appLocalized(dialog.page.title) + " " + dialog.page.version
    }

    var body: some View {
        VStack(spacing: 4) {
            if showsUpdate {
                Button { AppUpdateController.shared.openSidebarUpdate() } label: {
                    Group {
                        if dialog.page.showsProgress {
                            ProgressView(value: dialog.progress).progressViewStyle(.circular)
                                .controlSize(.small).tint(EditorTheme.focus)
                        } else {
                            AppLineIcon(kind: dialog.page.readyToInstall ? .checkCircle : .download, size: 19)
                        }
                    }
                    .frame(width: 34, height: 34)
                    .background(EditorTheme.focus.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                .foregroundStyle(EditorTheme.focus)
                .accessibilityLabel(updateHint)
                .help(updateHint)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            Button { EditorMenuBridge.shared.returnToRecorderRequest.send() } label: {
                AppLineIcon(kind: .record, size: 17).frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .foregroundStyle(EditorTheme.focus)
            .help(appLocalized("打开录制条")).accessibilityLabel(appLocalized("打开录制条"))
            Button { EditorMenuBridge.shared.recentProjectsRequest.send() } label: {
                AppLineIcon(kind: .projects, size: 16).frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .foregroundStyle(EditorTheme.bodyText)
            .help(appLocalized("最近项目")).accessibilityLabel(appLocalized("最近项目"))
        }
        .buttonStyle(.editorToolbarPress)
        .padding(.bottom, 8)
        .animation(SpringMotion.fade, value: showsUpdate)
    }
}
