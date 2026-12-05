import SwiftUI

/// Single unified toggle style for all recorder popovers (header switches and
/// option rows). Draws a crisp 30×18 mint-green capsule directly in SwiftUI —
/// identical size everywhere, no AppKit NSSwitch wrapper bloat, and no macOS
/// system-blue tint or focus ring bleed.
struct RecorderInputToggleStyle: ToggleStyle {
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, title: title)
    }

    private struct Surface: View {
        @Environment(\.isEnabled) private var isEnabled
        @FocusState private var hasFocus: Bool
        @State private var isHovered = false
        let configuration: Configuration
        let title: String

        private var isOn: Bool { configuration.isOn }

        var body: some View {
            Button {
                withAnimation(SpringMotion.standard) {
                    configuration.isOn.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                    Spacer(minLength: 8)
                    capsule
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($hasFocus)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { isHovered = $0 }
            .accessibilityLabel(title)
            .accessibilityValue(appLocalized(isOn ? "开关状态 · 开启" : "开关状态 · 关闭"))
            .accessibilityAddTraits(.isToggle)
        }

        private var capsule: some View {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? RecorderStyle.mint : RecorderStyle.chrome.opacity(isHovered ? 0.17 : 0.12))
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(
                                isOn ? Color.black.opacity(0.08) : RecorderStyle.chrome.opacity(0.08),
                                lineWidth: 0.5
                            )
                    }
                Capsule(style: .continuous)
                    .fill(Color.white)
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(0.14), radius: 1, y: 0.5)
                    .frame(width: 14, height: 14)
                    .padding(2)
            }
            .frame(width: 30, height: 18)
            .appKeyboardFocus(in: Capsule(), color: RecorderStyle.ink.opacity(0.40), isFocused: hasFocus)
            .animation(SpringMotion.standard, value: isOn)
            .animation(SpringMotion.hover, value: isHovered)
        }
    }
}
