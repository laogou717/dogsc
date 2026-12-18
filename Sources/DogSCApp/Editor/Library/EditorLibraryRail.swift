import SwiftUI

/// The rail persists when the library is folded. Only the two material
/// surfaces travel between cells. Labels stay in place during a quick reversal.
struct EditorLibraryRail: View {
    typealias Page = EditorLibraryPanel.Page
    static let width: CGFloat = 60
    var selected: Page?
    let onOpen: (Page) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Namespace private var motion
    @State private var hovered: Page?

    var body: some View {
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
                .padding(.vertical, 9)
                .animation(reduceMotion ? nil : SpringMotion.standard, value: selected)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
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
            .frame(width: 46)
            .frame(maxHeight: .infinity)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(EditorTheme.focus.opacity(scheme == .dark ? 0.123 : 0.081))
                        .matchedGeometryEffect(id: "item", in: motion)
                } else if hot {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(EditorTheme.controlWell)
                }
            }
            .frame(width: Self.width)
            .overlay(alignment: .leading) {
                if active {
                    Capsule().fill(EditorTheme.focus)
                        .frame(width: 2.5, height: 17)
                        .matchedGeometryEffect(id: "edge", in: motion)
                        .padding(.leading, 3)
                }
            }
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
