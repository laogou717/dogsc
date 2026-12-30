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
        .background(EditorTheme.toolSurface)
    }

    private func item(_ page: Page, compact: Bool, showsLabel: Bool) -> some View {
        let active = page == selected
        let hot = hovered == page
        return Button { onOpen(page) } label: {
            VStack(spacing: compact ? 2 : 4) {
                let size: CGFloat = compact ? 18 : 21
                if page == .ai {
                    AppLineIcon(kind: .sparkle, size: size)
                        .scaleEffect(active ? 1 : 0.94)
                        .animation(reduceMotion ? nil : SpringMotion.snappy, value: active)
                } else {
                    EditorShelfSymbol(shelf: page, amount: active ? 1 : 0)
                        .stroke(style: StrokeStyle(lineWidth: active ? 1.8 : 1.55, lineCap: .round, lineJoin: .round))
                        .frame(width: size, height: size)
                        .animation(reduceMotion ? nil : SpringMotion.snappy, value: active)
                }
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
        .help(active ? appLocalized("收起") : page.heading)
        .accessibilityLabel(page.heading)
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
    @ObservedObject private var recorder = WindowCoordinator.recorderControl

    var body: some View {
        let page = dialog.sidebarPage
        let preview = AppUpdateController.shared.canPreview
        let visible = page.showInSidebar || (preview && page.title.isEmpty)
        VStack(spacing: 4) {
            if visible {
                SidebarUpdateButton(page: page, progress: dialog.progress)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            Button { EditorMenuBridge.shared.toggleRecorderRequest.send() } label: {
                AppLineIcon(kind: .record, size: 17).frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .foregroundStyle(EditorTheme.focus)
            .background {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(EditorTheme.selectionWash)
                    .opacity(recorder.action == .show ? 0 : 1)
            }
            .disabled(recorder.action == .selecting)
            .help(recorder.action.title)
            .accessibilityLabel(recorder.action.title)
            .accessibilityAddTraits(recorder.action == .show ? [] : .isSelected)
            .accessibilityIdentifier("editor.recorder")
            Button { EditorMenuBridge.shared.recentProjectsRequest.send() } label: {
                AppLineIcon(kind: .projects, size: 16).frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .foregroundStyle(EditorTheme.bodyText)
            .help(appLocalized("最近项目")).accessibilityLabel(appLocalized("最近项目"))
        }
        .buttonStyle(.editorToolbarPress)
        .padding(.bottom, 8)
        .animation(SpringMotion.fade, value: visible)
    }
}

/// Keep the recorder and projects in the same positions throughout the update.
private struct SidebarUpdateButton: View {
    let page: UpdateDialog.Page
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            guard !page.showsProgress else { return }
            AppUpdateController.shared.openSidebarUpdate(on: page.id)
        } label: {
            icon.id(page.stage)
                .transition(.opacity)
                .frame(width: 36, height: 36)
                .background(EditorTheme.focus.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .foregroundStyle(EditorTheme.focus)
        .animation(reduceMotion ? nil : SpringMotion.fade, value: page.stage)
        .help(hint).accessibilityLabel(hint)
        .accessibilityIdentifier("editor.sidebar.update")
        .contextMenu {
            if page.stage == .downloading || page.stage == .checking, page.secondary != nil {
                Button(appLocalized(page.stage == .checking ? "取消" : "取消下载")) {
                    AppUpdateController.shared.updateDialog.choose(.secondary, on: page.id)
                }
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch page.stage {
        case .none, .offer:
            AppLineIcon(kind: .download, size: 20)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(EditorTheme.accent).frame(width: 6, height: 6)
                        .background(Circle().fill(EditorTheme.toolSurface).padding(-1.5))
                        .offset(x: 2, y: -2)
                }
        case .checking, .downloading, .preparing, .waiting, .installing:
            if page.stage == .downloading, let progress, progress > 0 {
                EditorProgressRing(fraction: progress)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || SpringMotion.reducesMotion)) { tick in
                    let turns = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    EditorProgressRing(fraction: 0.29).rotationEffect(.degrees(360 * turns))
                }
            }
        case .complete:
            EditorProgressRing(fraction: 1).overlay { AppLineIcon(kind: .check, size: 12) }
        case .failed:
            AppLineIcon(kind: .warning, size: 18).foregroundStyle(EditorTheme.destructiveText)
        }
    }

    private var hint: String {
        switch page.stage {
        case .none: return appLocalized("演示下载更新")
        case .offer: return appLocalized("更新后自动重启") + " · " + page.version
        case .failed: return appLocalized("更新提示") + " · " + page.notes
        default:
            let percent = progress.map { " " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? ""
            return appLocalized(page.title) + percent
        }
    }
}
