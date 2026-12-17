import SwiftUI

/// The rail persists when the library is folded. Only the two material
/// surfaces travel between cells. Labels stay in place during a quick reversal.
struct EditorLibraryRail: View {
    typealias Page = EditorLibraryPanel.Page
    static let width: CGFloat = 60
    var selected: Page?
    let onOpen: (Page) -> Void
    @Namespace private var motion
    @State private var hovered: Page?

    var body: some View {
        GeometryReader { size in
            let compact = size.size.height < 340
            let cell: CGFloat = compact ? 31 : 55
            let interval: CGFloat = compact ? 3 : 5
            ScrollView(.vertical) {
                VStack(spacing: interval) {
                    ForEach(Page.allCases) { page in
                        item(page, compact: compact)
                            .frame(width: Self.width, height: cell)
                    }
                }
                .padding(.vertical, 8)
                .animation(SpringMotion.standard, value: selected)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: Self.width)
        .background(EditorTheme.panelRaised)
    }

    private func item(_ page: Page, compact: Bool) -> some View {
        let active = page == selected
        let hot = hovered == page
        return Button { onOpen(page) } label: {
            VStack(spacing: 5) {
                EditorShelfSymbol(shelf: page, amount: active || hot ? 1 : 0)
                    .stroke(style: StrokeStyle(lineWidth: active ? 1.95 : 1.67, lineCap: .round, lineJoin: .round))
                    .frame(width: compact ? 19 : 21, height: compact ? 19 : 21)
                    .animation(SpringMotion.snappy, value: hot)
                if !compact {
                    Text(page.title)
                        .font(.appUI(size: 10.5, weight: .semibold))
                        .minimumScaleFactor(0.78).lineLimit(1)
                }
            }
            .foregroundStyle(active ? EditorTheme.focus : (hot ? EditorTheme.primaryText : EditorTheme.bodyText))
            .frame(width: 47)
            .frame(maxHeight: .infinity)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(EditorTheme.accent.opacity(0.085))
                        .matchedGeometryEffect(id: "item", in: motion)
                } else if hot {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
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
