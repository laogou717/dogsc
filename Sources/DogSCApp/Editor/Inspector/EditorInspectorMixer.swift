import AppKit
import SwiftUI

/// Related parameters stacked as rows.
struct EditorParameterGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Volume row

/// One audio channel: icon and name, a volume rail with an editable value,
/// and a mute toggle. Same row grammar as every other parameter.
struct EditorMixerStrip: View {
    let editorStore: EditorStore
    let title: String
    let icon: AppLineIcon.Kind
    let detail: String
    let volume: Binding<Double>
    let resetValue: Double
    let isMuted: Binding<Bool>
    let commandScope: EditorInteractionCommandScope
    let accessibilityStem: String
    let onError: (String) -> Void

    var body: some View {
        let muted = isMuted.wrappedValue
        // EDT-079 (声音): name, slider and value in one row, the mute button
        // after them; everything centred on the 30 pt row.
        HStack(alignment: .center, spacing: 6) {
            EditorTransactionalSliderRow(
                editorStore: editorStore,
                title: title,
                value: volume,
                range: 0...1,
                resetValue: resetValue,
                commandScope: commandScope,
                format: .percent,
                accessibilityTitle: String(format: appLocalized("%@音量"), appLocalized(title)),
                onError: onError
            )
            .disabled(muted)
            .opacity(muted ? 0.5 : 1)
            Button {
                isMuted.wrappedValue.toggle()
            } label: {
                AppLineIcon(kind: muted ? .speakerOff : icon, size: 15)
                    .foregroundStyle(muted ? EditorTheme.accent : EditorTheme.tertiaryText)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7))
            .help(appLocalized(muted ? "取消静音" : "静音"))
            .accessibilityLabel(String(format: appLocalized("%@启用"), appLocalized(title)))
            .accessibilityValue(appLocalized(muted ? "开关状态 · 关闭" : "开关状态 · 开启"))
            .accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("\(accessibilityStem).enabled")
        }
        .frame(minHeight: EditorPropertyRowMetrics.height)
        .help(appLocalized(detail))
        .accessibilityElement(children: .contain)
    }
}

/// A channel the recording did not capture.
struct EditorMixerGhostStrip: View {
    let title: String
    let icon: AppLineIcon.Kind

    var body: some View {
        HStack(spacing: EditorPropertyRowMetrics.gap) {
            Text(appLocalized(title))
                .font(.appUI(size: 13))
                .foregroundStyle(EditorTheme.tertiaryText)
                .frame(width: EditorPropertyRowMetrics.labelWidth, alignment: .leading)
            Text(appLocalized("未录制"))
                .font(.appUI(size: 12.5))
                .foregroundStyle(EditorTheme.tertiaryText)
            Spacer(minLength: 8)
        }
        .frame(height: EditorPropertyRowMetrics.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: appLocalized("%@未录制"), appLocalized(title)))
    }
}
