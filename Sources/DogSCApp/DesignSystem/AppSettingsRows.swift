import AppKit
import SwiftUI

// MARK: - Page structure

/// The page lead can wrap independently of control alignment below.
struct SettingsPageHeader: View {
    let title: String
    let lead: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(appLocalized(title))
                .font(.appUI(size: 22, weight: .semibold))
                .foregroundStyle(EditorTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            Text(appLocalized(lead))
                .font(.appUI(size: 13))
                .foregroundStyle(EditorTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A run of rows with an optional quiet heading.
struct SettingsGroup<Content: View>: View {
    var header: String?
    var icon: AppLineIcon.Kind?
    @ViewBuilder let content: () -> Content

    init(_ header: String? = nil, icon: AppLineIcon.Kind? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.header = header
        self.icon = icon
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let header {
                HStack(spacing: 7) {
                    if let icon { AppLineIcon(kind: icon, size: 17) }
                    Text(appLocalized(header))
                }
                .font(.appUI(size: 14, weight: .semibold))
                .foregroundStyle(EditorTheme.bodyText)
                .padding(.leading, 2)
                .accessibilityAddTraits(.isHeader)
            }
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .background(EditorTheme.panelRaised, in: shape)
            .overlay { shape.strokeBorder(EditorTheme.chrome(0.08), lineWidth: 1).allowsHitTesting(false) }
        }
        .padding(.top, 22)
    }
}

/// Measure the actual controls, including any device name or translated
/// actions. When the text column would collapse, place the controls below
/// without rebuilding the buttons or losing keyboard focus.
struct SettingsLineLayout: Layout {
    private struct Line {
        let width: CGFloat
        let label: CGSize
        let controls: CGSize
        let stacked: Bool

        var height: CGFloat {
            stacked ? label.height + 10 + controls.height : max(label.height, controls.height)
        }
    }

    private func measure(_ width: CGFloat?, _ views: Subviews) -> Line {
        let label = views[0].sizeThatFits(.unspecified)
        let controls = views[1].sizeThatFits(.unspecified)
        let available = width ?? (label.width + 20 + controls.width)
        let remaining = available - 20 - controls.width
        let stacked = remaining < min(label.width, 204)
        let fittedLabel = views[0].sizeThatFits(.init(width: stacked ? available : remaining, height: nil))
        let fittedControls = controls.width > available
            ? views[1].sizeThatFits(.init(width: available, height: nil)) : controls
        return Line(width: available, label: fittedLabel, controls: fittedControls, stacked: stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let line = measure(proposal.width, subviews)
        return CGSize(width: line.width, height: line.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let line = measure(bounds.width, subviews)
        let labelY = line.stacked ? bounds.minY : bounds.midY - line.label.height / 2
        let controlsY = line.stacked ? bounds.maxY - line.controls.height : bounds.midY - line.controls.height / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: labelY), proposal: .init(line.label))
        subviews[1].place(at: CGPoint(x: bounds.maxX - line.controls.width, y: controlsY), proposal: .init(line.controls))
    }
}

extension View {
    func settingsLineStyle(last: Bool) -> some View {
        padding(.vertical, 12)
            .frame(minHeight: 56)
            .overlay(alignment: .bottom) {
                if !last { Rectangle().fill(EditorTheme.chrome(0.075)).frame(height: 1) }
            }
            .accessibilityElement(children: .contain)
    }
}

/// One setting: its name (and a quiet second line) on the left, the control
/// on the right, a hairline beneath unless it closes its group.
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var showsDivider = true
    @ViewBuilder let control: () -> Control

    init(_ title: String, detail: String? = nil, last: Bool = false,
         @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.detail = detail
        self.showsDivider = !last
        self.control = control
    }

    var body: some View {
        SettingsLineLayout {
            VStack(alignment: .leading, spacing: 4) {
                Text(appLocalized(title))
                    .font(.appUI(size: 14, weight: .medium))
                    .foregroundStyle(EditorTheme.primaryText)
                if let detail, !detail.isEmpty {
                    Text(appLocalized(detail))
                        .font(.appUI(size: 12.5))
                        .lineSpacing(2)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) { control() }
        }
        .settingsLineStyle(last: !showsDivider)
    }
}

// MARK: - Controls

/// The flat buttons of Settings and the export sheet: a filled well, a
/// transparent ghost, or the window's one accent action.
struct AppSheetButtonStyle: ButtonStyle {
    enum Kind { case normal, ghost, primary }
    var kind: Kind = .normal
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, kind: kind, large: large)
    }

    private struct Surface: View {
        let configuration: Configuration
        let kind: Kind
        let large: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            let pressed = configuration.isPressed && isEnabled
            let hover = hovered && isEnabled
            configuration.label
                .font(.appUI(size: large ? 14 : 13.5, weight: .medium))
                .foregroundStyle(foreground(hover: hover))
                .padding(.horizontal, kind == .primary ? 16 : 12)
                .frame(height: large ? 36 : 32)
                .background(background(hover: hover, pressed: pressed), in: shape)
                .contentShape(shape)
                .appKeyboardFocus(in: shape)
                .opacity(isEnabled ? 1 : 0.42)
                .onHover { hovered = $0 }
                .animation(SpringMotion.micro, value: hovered)
                .animation(SpringMotion.micro, value: pressed)
        }

        private func foreground(hover: Bool) -> Color {
            switch kind {
            case .normal: EditorTheme.primaryText
            case .ghost: hover ? EditorTheme.primaryText : EditorTheme.secondaryText
            case .primary: EditorTheme.onAccentFill
            }
        }

        private func background(hover: Bool, pressed: Bool) -> AnyShapeStyle {
            switch kind {
            case .normal:
                AnyShapeStyle(EditorTheme.chrome(pressed ? 0.11 : hover ? 0.08 : 0.045))
            case .ghost:
                AnyShapeStyle(EditorTheme.chrome(pressed ? 0.08 : hover ? 0.045 : 0))
            case .primary:
                AnyShapeStyle(EditorTheme.accent.opacity(pressed ? 0.82 : hover ? 0.9 : 1))
            }
        }
    }
}

extension ButtonStyle where Self == AppSheetButtonStyle {
    static var appSheet: AppSheetButtonStyle { AppSheetButtonStyle() }
    static var appSheetGhost: AppSheetButtonStyle { AppSheetButtonStyle(kind: .ghost) }
    static var appSheetPrimary: AppSheetButtonStyle { AppSheetButtonStyle(kind: .primary) }
    static func appSheet(_ kind: AppSheetButtonStyle.Kind, large: Bool = false) -> AppSheetButtonStyle {
        AppSheetButtonStyle(kind: kind, large: large)
    }
}

/// A segmented choice: a 2-point track, a raised thumb, optional quiet
/// second words beside each title ("60 更流畅").
struct AppSegmentedChoice<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var icon: ((Option) -> AppLineIcon.Kind)? = nil
    var note: ((Option) -> String?)? = nil
    /// Settings rows give each option the same minimum width; the export
    /// sheet stretches the track across its column.
    var optionMinWidth: CGFloat? = 60
    var fillsWidth = false
    var compact = false
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let selected = selection == option
                Button {
                    withAnimation(compact ? SpringMotion.panel : SpringMotion.snappy) { selection = option }
                } label: {
                    HStack(spacing: 6) {
                        if let icon {
                            AppLineIcon(kind: icon(option), size: compact ? 13 : 15)
                                .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.secondaryText)
                        }
                        Text(appLocalized(label(option)))
                            .font(.appUI(size: compact ? 12 : 13, weight: .medium))
                            .foregroundStyle(selected ? EditorTheme.primaryText : EditorTheme.secondaryText)
                            .minimumScaleFactor(compact ? 0.85 : 1)
                        if let small = note?(option) {
                            Text(appLocalized(small))
                                .font(.appUI(size: 11))
                                .foregroundStyle(EditorTheme.tertiaryText)
                        }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, compact ? 4 : 10)
                    .frame(minWidth: compact ? 0 : optionMinWidth.map { $0 - 4 }, maxWidth: fillsWidth ? .infinity : nil)
                    .frame(height: compact ? 26 : 28)
                    .background {
                        if selected {
                            EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .matchedGeometryEffect(id: "thumb", in: thumb)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityLabel(appLocalized(label(option)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// A pull-down showing the current value with a small chevron.
struct SettingsMenu<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items

    init(_ title: String, @ViewBuilder items: @escaping () -> Items) {
        self.title = title
        self.items = items
    }

    var body: some View {
        Menu {
            items()
        } label: {
            SettingsMenuLabel(title: title)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(title)
    }
}

private struct SettingsMenuLabel: View {
    let title: String
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            AppLineIcon(kind: .chevronDown, size: 10)
                .foregroundStyle(EditorTheme.secondaryText)
        }
        .font(.appUI(size: 13))
        .foregroundStyle(EditorTheme.primaryText)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 30)
        .background(EditorTheme.chrome(hovered ? 0.08 : 0.045),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

/// The path and folder glyph are one Finder target. The full path remains
/// available on hover and to VoiceOver even when the middle is abbreviated.
struct SettingsPathControl: View {
    let url: URL
    let action: () -> Void

    var body: some View {
        Button { AppPreferences.openFolderInFinder(url) } label: {
            HStack(spacing: 6) {
                AppLineIcon(kind: .folder, size: 15)
                Text((url.path as NSString).abbreviatingWithTildeInPath)
                    .font(.appUI(size: 12.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 202, alignment: .leading)
            }
            .foregroundStyle(EditorTheme.bodyText)
            .padding(.horizontal, 6)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: EditorInterfaceRadius.control))
        .help(url.path)
        .accessibilityLabel(appLocalized("在访达中打开"))
        .accessibilityValue(url.path)
        Button(appLocalized("更改"), action: action)
            .buttonStyle(.appSheet)
    }
}

struct SettingsStatusPill: View {
    enum Kind { case ok, missing, later }
    let text: String
    let kind: Kind

    init(text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }

    init(text: String, positive: Bool) {
        self.init(text: text, kind: positive ? .ok : .missing)
    }

    var body: some View {
        HStack(spacing: 5) {
            if kind == .ok { AppLineIcon(kind: .check, size: 12) }
            Text(appLocalized(text))
        }
        .font(.appUI(size: 12, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(fill, in: Capsule(style: .continuous))
    }

    private var tint: Color {
        switch kind {
        case .ok: EditorTheme.success
        case .missing: EditorTheme.destructiveText
        case .later: EditorTheme.secondaryText
        }
    }

    private var fill: Color {
        switch kind {
        case .ok: EditorTheme.success.opacity(0.13)
        case .missing: EditorTheme.destructiveText.opacity(0.12)
        case .later: EditorTheme.chrome(0.045)
        }
    }
}

/// One key cap: monospaced, a soft well, no outline.
struct SettingsKeyCap: View {
    let key: String

    var body: some View {
        Text(appLocalized(key))
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 20)
            .background(EditorTheme.chrome(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

struct SettingsLanguageMenu: View {
    @ObservedObject private var languageSettings = AppLanguageSettings.shared

    var body: some View {
        SettingsMenu(languageSettings.selection.label) {
            Picker(appLocalized("界面语言"), selection: Binding(
                get: { languageSettings.selection },
                set: { languageSettings.select($0) }
            )) {
                ForEach(AppLanguagePreference.allCases) { language in
                    Text(language.label).tag(language)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .accessibilityLabel(appLocalized("界面语言"))
    }
}

// MARK: - Permissions

enum SettingsPermissionStatus: Equatable {
    case granted
    case askLater
    case missing
}

struct SettingsPermissionItem: Identifiable {
    let title: String
    let detail: String
    let icon: AppLineIcon.Kind
    let required: Bool
    let status: SettingsPermissionStatus
    let pane: String
    var id: String { pane }
}

/// Permissions are grouped by requirement rather than repeating a badge on every row.
struct SettingsPermissionRow: View {
    let item: SettingsPermissionItem
    var last = false
    let enable: () -> Void

    var body: some View {
        SettingsLineLayout {
            HStack(spacing: 12) {
                AppLineIcon(kind: item.icon, size: 20)
                    .foregroundStyle(item.status == .granted ? EditorTheme.focus : EditorTheme.bodyText)
                    .frame(width: 26, height: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appLocalized(item.title))
                        .font(.appUI(size: 14, weight: .medium))
                        .foregroundStyle(EditorTheme.primaryText)
                    Text(appLocalized(item.detail))
                        .font(.appUI(size: 12.5))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                switch item.status {
                case .granted:
                    SettingsStatusPill(text: "已开启", kind: .ok)
                case .missing, .askLater:
                    Button(action: enable) {
                        HStack(spacing: 5) {
                            Text(appLocalized("打开设置"))
                            AppLineIcon(kind: .external, size: 12)
                        }
                    }
                    .buttonStyle(.appSheet)
                    .accessibilityValue(appLocalized("未开启"))
                }
            }
        }
        .settingsLineStyle(last: last)
    }
}
