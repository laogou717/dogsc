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

    var body: some View {
        let page = dialog.page
        let preview = AppUpdateController.shared.canPreview
        let visible = page.showInSidebar || (preview && page.title.isEmpty)
        VStack(spacing: 4) {
            if visible {
                SidebarUpdateButton(page: page, progress: dialog.progress, preview: preview)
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
        .animation(SpringMotion.fade, value: visible)
    }
}

/// Keep the recorder and projects in the same positions throughout the update.
private struct SidebarUpdateButton: View {
    let page: UpdateDialog.Page
    let progress: Double?
    let preview: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var restartDeferred = false

    var body: some View {
        Button {
            guard !page.showsProgress else { return }
            if page.readyToInstall && !preview && WindowCoordinator.updateRequiresWaiting {
                restartDeferred = true
                return
            }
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
            if page.stage == .downloading, page.secondary != nil {
                Button(appLocalized("取消下载")) {
                    AppUpdateController.shared.updateDialog.choose(.secondary, on: page.id)
                }
            }
        }
        .task(id: restartDeferred) {
            if restartDeferred {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                restartDeferred = false
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch page.stage {
        case .none, .offer:
            AppLineIcon(kind: .download, size: 20)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(EditorTheme.accent).frame(width: 6, height: 6)
                        .background(Circle().fill(EditorTheme.panelRaised).padding(-1.5))
                        .offset(x: 2, y: -2)
                }
        case .downloading, .preparing, .installing:
            if page.stage == .downloading, let progress, progress > 0 {
                EditorProgressRing(fraction: progress)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || SpringMotion.reducesMotion)) { tick in
                    let turns = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    EditorProgressRing(fraction: 0.29).rotationEffect(.degrees(360 * turns))
                }
            }
        case .ready:
            VStack(spacing: 1) {
                AppLineIcon(kind: restartDeferred ? .clock : .refresh, size: 17)
                Text(appLocalized(restartDeferred ? "稍后" : "重启"))
                    .font(.appUI(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.72)
            }
        case .complete:
            EditorProgressRing(fraction: 1).overlay { AppLineIcon(kind: .check, size: 12) }
        case .failed:
            AppLineIcon(kind: .warning, size: 18).foregroundStyle(EditorTheme.destructiveText)
        }
    }

    private var hint: String {
        if restartDeferred { return appLocalized("请等录制、保存或导出完成后再重启。") }
        switch page.stage {
        case .none: return appLocalized("演示下载更新")
        case .offer: return appLocalized("下载更新") + " " + page.version
        case .ready: return appLocalized(preview ? "演示重启更新" : "安装并重新启动")
        case .failed: return appLocalized("更新提示") + " · " + page.notes
        default:
            let percent = progress.map { " " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? ""
            return appLocalized(page.title) + percent
        }
    }
}
