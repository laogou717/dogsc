import SwiftUI

enum LibraryScope: Hashable {
    case home, all, recent, favorites, folder(UUID)
    var folder: UUID? {
        if case let .folder(id) = self { return id }
        return nil
    }
}

enum LibrarySort: String, CaseIterable {
    case modified = "最近修改"
    case opened = "最近打开"
    case name = "名称"
}

/// Store the view the user actually left, including a search or expanded trace.
/// Changing those controls alone doesn't add a navigation step.
@MainActor @Observable
final class LibraryNavigation {
    struct Page {
        var scope = LibraryScope.home
        var search = ""
        var grid = false
        var expanded: String?
        var sort = LibrarySort.modified
    }

    var page = Page()
    private var previous: [Page] = []
    private var next: [Page] = []
    var canGoBack: Bool { !previous.isEmpty }
    var canGoForward: Bool { !next.isEmpty }

    func visit(_ scope: LibraryScope) {
        guard page.scope != scope else { return }
        previous.append(page)
        next.removeAll()
        page = Page(scope: scope, grid: scope.folder != nil || page.grid, sort: page.sort)
    }

    func back() {
        guard let destination = previous.popLast() else { return }
        next.append(page)
        page = destination
    }

    func forward() {
        guard let destination = next.popLast() else { return }
        previous.append(page)
        page = destination
    }

    func removed(folder id: UUID) {
        previous.removeAll { $0.scope.folder == id }
        next.removeAll { $0.scope.folder == id }
        if page.scope.folder == id { page = previous.popLast() ?? Page(grid: page.grid, sort: page.sort) }
    }
}

struct LibraryHistoryButtons: View {
    let navigation: LibraryNavigation
    let motion: InspectorMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            button(back: true)
            button(back: false)
        }
    }

    private func button(back: Bool) -> some View {
        let title = appLocalized(back ? "后退" : "前进")
        let available = back ? navigation.canGoBack : navigation.canGoForward
        let progress = min(1, max(0, (back ? motion.fraction : -motion.fraction) / InspectorSwipe.commitFraction))
        return Button {
            if back { navigation.back() } else { navigation.forward() }
        } label: {
            AppLineIcon(kind: back ? .chevronLeft : .chevron, size: 17)
                .foregroundStyle(progress > 0 ? EditorTheme.focus : EditorTheme.bodyText)
                .offset(x: reduceMotion ? 0 : progress * (back ? -2 : 2))
                .frame(width: 27, height: 28)
                .background(EditorTheme.selectionWash.opacity(progress), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .disabled(!available)
        .keyboardShortcut(back ? "[" : "]", modifiers: .command)
        .accessibilityLabel(title).help(title)
    }
}
