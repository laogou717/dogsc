import AppKit
import SwiftUI

private struct AppChoicePress: Sendable {
    var pressed = false
    var wasSelected = false
}

private struct AppChoicePressKey: EnvironmentKey {
    static let defaultValue = AppChoicePress()
}

private extension EnvironmentValues {
    var appChoicePress: AppChoicePress {
        get { self[AppChoicePressKey.self] }
        set { self[AppChoicePressKey.self] = newValue }
    }
}

struct AppChoiceButton<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    let label: Label
    @StateObject private var feedback = AppChoiceFeedback()
    @Environment(\.isEnabled) private var isEnabled

    init(isSelected: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.isSelected = isSelected
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button {
            feedback.activate(wasSelected: isSelected)
            action()
        } label: {
            label
        }
        .buttonStyle(AppChoicePressStyle(isSelected: isSelected, feedback: feedback))
        .onDisappear { feedback.reset() }
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard isEnabled,
                  press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
            feedback.activate(wasSelected: isSelected)
            action()
            return .handled
        }
    }
}

@MainActor
private final class AppChoiceFeedback: ObservableObject {
    @Published private(set) var press = AppChoicePress()
    private var nativeIsPressed = false

    func trackPress(_ pressed: Bool, wasSelected: Bool) {
        guard pressed != nativeIsPressed else { return }
        nativeIsPressed = pressed
        press = AppChoicePress(pressed: pressed, wasSelected: wasSelected)
    }

    func activate(wasSelected: Bool) {
        if press.pressed {
            press = AppChoicePress(pressed: false, wasSelected: wasSelected)
        }
    }

    func reset() {
        nativeIsPressed = false
        press = AppChoicePress()
    }
}

private struct AppChoicePressStyle: ButtonStyle {
    let isSelected: Bool
    let feedback: AppChoiceFeedback

    func makeBody(configuration: Configuration) -> some View {
        PressBody(configuration: configuration, isSelected: isSelected, feedback: feedback)
    }

    private struct PressBody: View {
        let configuration: Configuration
        let isSelected: Bool
        @ObservedObject var feedback: AppChoiceFeedback
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .environment(\.appChoicePress, feedback.press)
                .opacity(isEnabled ? 1 : 0.45)
                .onChange(of: configuration.isPressed) { _, pressed in
                    feedback.trackPress(pressed && isEnabled, wasSelected: isSelected)
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { feedback.reset() }
                }
        }
    }
}

struct AppChoiceContentFeedback: ViewModifier {
    @Environment(\.appChoicePress) private var press

    func body(content: Content) -> some View {
        let engaged = press.pressed && press.wasSelected
        content
            .opacity(engaged ? 0.7 : 1)
            .animation(SpringMotion.micro, value: engaged)
    }
}

struct AppChoiceIconFeedback: ViewModifier {
    @Environment(\.appChoicePress) private var press

    func body(content: Content) -> some View {
        let engaged = press.pressed && !press.wasSelected
        content
            .opacity(engaged ? 0.6 : 1)
            .animation(SpringMotion.micro, value: engaged)
    }
}
