import SwiftUI

/// One disclosure rhythm across canvas, layer and motion tools. Collapse
/// belongs to the controls, not to the project or the undo history.
struct EditorInspectorSection<Content: View>: View {
    let title: String
    let icon: AppLineIcon.Kind?
    let detail: String?
    let showsTitle: Bool
    let content: Content
    @State private var expanded = true

    init(_ title: String, icon: AppLineIcon.Kind? = nil, detail: String? = nil,
         showsTitle: Bool = true, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.detail = detail
        self.showsTitle = showsTitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsTitle {
                if let icon {
                    Button {
                        withAnimation(SpringMotion.wash) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 7) {
                            AppLineIcon(kind: icon, size: 16)
                            Text(appLocalized(title))
                                .font(.appUI(size: 13, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                            Spacer(minLength: 0)
                            if let detail {
                                Text(detail)
                                    .font(.appUI(size: 11, weight: .medium))
                                    .foregroundStyle(EditorTheme.secondaryText)
                                    .lineLimit(1)
                            }
                            AppLineIcon(kind: .chevronDown, size: 12)
                                .foregroundStyle(EditorTheme.tertiaryText)
                                .rotationEffect(.degrees(expanded ? 0 : -90))
                        }
                        .foregroundStyle(EditorTheme.primaryText)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.editorToolbarPress)
                    .padding(.horizontal, -6)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(appLocalized(expanded ? "已展开" : "已收起"))
                } else {
                    Text(appLocalized(title))
                        .font(.appUI(size: 13, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            if expanded || !showsTitle || icon == nil {
                VStack(alignment: .leading, spacing: 8) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.editorInsideTile, true)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(EditorTheme.hairline).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized(title))
    }
}

/// A well (a segmented track, a bar's groove, a secondary button) inside a
/// tile is cut out of that tile in the panel's own tone, rather than adding
/// one more grey on top of its grey. Outside tiles the shared track grey stays.
enum EditorWell {
    /// Every segmented track is the same recessed well, inside a tile or not;
    /// the white thumb on it marks the choice.
    static func fill(insideTile: Bool) -> Color {
        EditorTheme.controlWell
    }
}

private struct EditorInsideTileKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside a section tile: nested groups drop their own card fill
    /// so surfaces never stack two greys deep.
    var editorInsideTile: Bool {
        get { self[EditorInsideTileKey.self] }
        set { self[EditorInsideTileKey.self] = newValue }
    }
}

/// The one shape for explanatory notes inside a page: a flat card with a
/// small glyph, an optional title and quiet detail lines.
struct EditorInfoNote: View {
    var systemImage: String = "info.circle"
    var title: String? = nil
    let lines: [String]
    @Environment(\.editorInsideTile) private var insideTile

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            EditorSymbol(systemImage, size: 15.5)
                .font(.appUI(size: 12, weight: .medium))
                .foregroundStyle(EditorTheme.tertiaryText)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(appLocalized(title))
                        .font(.appUI(size: 12, weight: .semibold))
                        .foregroundStyle(EditorTheme.primaryText.opacity(0.86))
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.appUI(size: 12)).monospacedDigit()
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, insideTile ? 0 : 12)
        .padding(.vertical, insideTile ? 2 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EditorTheme.cardFill.opacity(insideTile ? 0 : 1),
                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.tile, style: .continuous))
    }
}

/// Compact product-owned empty state for a missing or stale inspector
/// context. System `ContentUnavailableView` is intentionally avoided here:
/// its document-style scale overwhelms a narrow inspector and cannot express
/// the direct action that releases an invalid selection.
struct EditorInspectorEmptyState: View {
    let title: String
    let detail: String
    let systemImage: String
    var actionTitle: String? = nil
    var actionSystemImage = "arrow.uturn.backward"
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            EditorSymbol(systemImage, size: 21)
                .font(.appUI(size: 15, weight: .semibold))
                .foregroundStyle(EditorTheme.focus)
                .frame(width: 38, height: 38)
                .background(
                    EditorTheme.selectionWash,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(EditorTheme.accent.opacity(0.28), lineWidth: 0.75)
                }

            VStack(spacing: 4) {
                Text(appLocalized(title))
                    .font(EditorTypography.controlLabel)
                    .foregroundStyle(EditorTheme.primaryText)
                Text(appLocalized(detail))
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let actionTitle, let action {
                Button(action: action) {
                    EditorSymbolLabel(appLocalized(actionTitle), systemImage: actionSystemImage)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.editorQuiet)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: EditorInterfaceRadius.group, style: .continuous)
                .fill(EditorTheme.groupSurface)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Capsule segmented switch used in place of system segmented pickers inside
/// the inspector.
struct EditorSegmentedControl<Option: Hashable>: View {
    let options: [Option]
    let title: (Option) -> String
    var compactTitle: ((Option) -> String?)? = nil
    var icon: (Option) -> String? = { _ in nil }
    var accessibilityTitle: ((Option) -> String)? = nil
    var optionHelp: ((Option) -> String)? = nil
    @Binding var selection: Option
    @Environment(\.recordingDesignControls) private var recordingColors
    @Namespace private var segmentNamespace
    @Environment(\.editorInsideTile) private var insideTile
    @State private var hoveredOption: Option?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                let localizedTitle = appLocalized(title(option))
                AppChoiceButton(isSelected: isSelected) {
                    withAnimation(SpringMotion.snappy) {
                        selection = option
                    }
                } label: {
                    ZStack {
                        if isSelected {
                            // The settings thumb: one raised slab travelling in a recessed track.
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill((recordingColors ? RecordingDesign.raised : EditorTheme.segmentThumb))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder((recordingColors ? RecordingDesign.line : EditorTheme.hairline), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                                .matchedGeometryEffect(id: "segmentActiveIndicator", in: segmentNamespace)
                        } else if hoveredOption == option {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(EditorTheme.chrome(EditorStateWash.hover))
                        }
                        Group {
                            if let systemName = icon(option) {
                                HStack(spacing: 6) {
                                    Group {
                                        if let kind = EditorToolbarIconSurface.lineIcon(for: systemName) {
                                            AppLineIcon(kind: kind, size: 13)
                                        } else {
                                            EditorSymbol(systemName, size: 13)
                                        }
                                    }
                                    .modifier(AppChoiceIconFeedback())
                                    Text(localizedTitle)
                                }
                            } else if let compact = compactTitle?(option) {
                                ViewThatFits(in: .horizontal) {
                                    Text(localizedTitle).fixedSize(horizontal: true, vertical: false)
                                    Text(appLocalized(compact))
                                }
                                .padding(.horizontal, 6)
                                .modifier(AppChoiceIconFeedback())
                            } else {
                                Text(localizedTitle)
                                    .modifier(AppChoiceIconFeedback())
                            }
                        }
                        .modifier(AppChoiceContentFeedback())
                        .font(.appUI(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            isSelected
                                ? (recordingColors ? RecordingDesign.ink : EditorTheme.primaryText)
                                : hoveredOption == option ? (recordingColors ? RecordingDesign.ink : EditorTheme.primaryText) : (recordingColors ? RecordingDesign.secondary : EditorTheme.secondaryText)
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    // The whole segment is the target. Without an explicit
                    // shape only the glyphs hit-test, and the pressed glyph
                    // shrinks, so a release could land "outside" the button.
                    .contentShape(Rectangle())
                }

                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering { hoveredOption = option }
                    else if hoveredOption == option { hoveredOption = nil }
                }
                .help(appLocalized(optionHelp?(option) ?? title(option)))
                .accessibilityLabel(accessibilityTitle.map { appLocalized($0(option)) } ?? localizedTitle)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background((recordingColors ? RecordingDesign.fill : EditorWell.fill(insideTile: insideTile)),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .animation(SpringMotion.micro, value: hoveredOption)
        // Per-option exits can be missed when a page swap moves the control
        // under a still pointer; the track as a whole always clears hover.
        .onHover { inside in
            if !inside { hoveredOption = nil }
        }
        .onChange(of: selection) { _, _ in hoveredOption = nil }
        .onDisappear { hoveredOption = nil }
    }
}

/// Compact visual selector for categories that are easier to recognize by
/// icon and label than by squeezing every option into one long segmented row.
struct EditorTileSelector<Option: Hashable>: View {
    let options: [Option]
    let title: (Option) -> String
    let icon: (Option) -> String
    @Binding var selection: Option
    var columnCount = 3
    @Namespace private var tileNamespace
    @Environment(\.editorInsideTile) private var insideTile

    var body: some View {
        // Keep these small option groups mounted so keyboard navigation can
        // reach every tile before it scrolls into the inspector's visible area.
        EditorTileSelectorLayout(maximumColumnCount: max(columnCount, 1)) {
            ForEach(options, id: \.self) { option in
                EditorTileSelectorButton(
                    title: title(option),
                    icon: icon(option),
                    isSelected: selection == option,
                    namespace: tileNamespace
                ) {
                    withAnimation(SpringMotion.snappy) {
                        selection = option
                    }
                }
            }
        }
        .padding(4)
        .accessibilityElement(children: .contain)
    }
}

private struct EditorTileSelectorLayout: Layout {
    let maximumColumnCount: Int
    private let spacing: CGFloat = 6

    /// Four square tiles a row (fewer options keep the same size).
    private func metrics(_ width: CGFloat) -> (columns: Int, side: CGFloat) {
        let columns = 4
        return (columns, max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max($0, 0) : nil } ?? 280
        let m = metrics(width)
        let rows = (subviews.count + m.columns - 1) / m.columns
        return CGSize(width: width, height: CGFloat(rows) * m.side + CGFloat(max(rows - 1, 0)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let m = metrics(bounds.width)
        for (index, subview) in subviews.enumerated() {
            subview.place(
                at: CGPoint(x: bounds.minX + CGFloat(index % m.columns) * (m.side + spacing),
                            y: bounds.minY + CGFloat(index / m.columns) * (m.side + spacing)),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: m.side, height: m.side)
            )
        }
    }
}

private struct EditorTileSelectorButton: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        // EDT-079: a square tile — the option drawn large in the middle, its
        // name small at the foot; the chosen one gets an accent ring.
        AppChoiceButton(isSelected: isSelected, action: action) {
            VStack(spacing: 3) {
                Spacer(minLength: 0)
                Group {
                    if let kind = EditorToolbarIconSurface.lineIcon(for: icon) {
                        AppLineIcon(kind: kind, size: 22)
                    } else {
                        EditorSymbol(icon, size: 22)
                    }
                }
                .modifier(AppChoiceIconFeedback())
                .foregroundStyle(EditorTheme.chrome(isSelected ? 0.9 : 0.7))
                Spacer(minLength: 0)
                Text(appLocalized(title))
                    .font(.appUI(size: 10.5))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.bottom, 4)
            }
            .modifier(AppChoiceContentFeedback())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(EditorTheme.chrome(isHovered && !isSelected ? 0.08 : 0.045))
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                        .strokeBorder(EditorTheme.accent, lineWidth: 1.5)
                        .padding(-3.5)
                        .matchedGeometryEffect(id: "activeTileSelector", in: namespace)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }

        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.group, style: .continuous))
        .onHover { hovering in
            withAnimation(SpringMotion.hover) {
                isHovered = hovering
            }
        }
        .onChange(of: isSelected) { _, _ in isHovered = false }
        .help(appLocalized(title))
        .accessibilityLabel(appLocalized(title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
