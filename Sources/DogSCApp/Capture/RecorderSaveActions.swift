import SwiftUI

/// The same full-width native first-click target as the recorder toolbar.
/// Labels and glyphs are visual only; one target owns the entire row.
struct RecorderSaveActionRow: View {
    let title: String
    let symbol: String
    var detail: String? = nil
    var enabled = true
    var showsChevron = true
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                EditorSymbol(symbol, size: 13).font(.system(size: 13, weight: .medium)).frame(width: 18)
                    .foregroundStyle(EditorTheme.secondaryText)
                Text(appLocalized(title)).font(.appUI(size: 13)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let detail {
                    Text(appLocalized(detail)).font(.appUI(size: 12, weight: .medium)).foregroundStyle(EditorTheme.secondaryText)
                }
                if showsChevron {
                    AppLineIcon(kind: .chevronLeft, size: 11).rotationEffect(.degrees(180)).foregroundStyle(EditorTheme.tertiaryText)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36)
            .scaleEffect(pressed ? 0.98 : 1)
            .animation(SpringMotion.contact, value: pressed)
            .allowsHitTesting(false).accessibilityHidden(true)
            RecorderActionTrigger(action: action, accessibilityLabel: appLocalized(title), isEnabled: enabled,
                                  cornerRadius: 9, highlightOpacity: 0.05, onPressChange: { pressed = $0 })
        }
        .frame(maxWidth: .infinity, minHeight: 36)
        .opacity(enabled ? 1 : 0.4)
    }
}

/// Fixed leading labels and a shared trailing switch edge; native Toggle keeps
/// keyboard/accessibility semantics and makes the whole row clickable.
struct RecorderSaveToggleRow: View {
    let title: String
    var symbol: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 10) {
                if let symbol {
                    EditorSymbol(symbol, size: 13).font(.system(size: 13, weight: .medium)).frame(width: 18)
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                Text(appLocalized(title)).font(.appUI(size: 13))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(RecorderInputToggleStyle(title: appLocalized(title)))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 34)
    }
}

/// An untouched switch follows the default scene, including custom
/// cursor packs. Changing back to the inherited setting clears the override.
struct RecordingPointerChoice: View {
    var inRecorder = false
    @AppStorage(AppPreferences.recordingShowsPointerKey) private var override: Bool?
    @State private var inherited = true

    var body: some View {
        let shows = Binding<Bool>(
            get: { override ?? inherited },
            set: { override = $0 == inherited ? nil : $0 }
        )
        Group {
            if inRecorder {
                RecorderSaveToggleRow(title: "显示鼠标与点击", isOn: shows)
            } else {
                EditorToggle(isOn: shows).accessibilityLabel(appLocalized("显示鼠标与点击"))
            }
        }
        .onAppear { inherited = EditorStylePresetStore.selectedPreset?.cursor.assetID != .hidden }
        .help(appLocalized("仍保留指针轨迹，可在剪辑台更改显示方式。"))
    }
}
