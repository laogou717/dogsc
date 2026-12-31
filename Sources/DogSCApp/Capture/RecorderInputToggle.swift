import SwiftUI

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
            SkySwitchTrack(isOn: isOn, hovered: isHovered, focused: hasFocus)
        }
    }
}
