import AppKit
import SwiftUI

// Shared recorder/settings/editor selection feedback. Layout and hit regions
// stay fixed while only the designated foreground content responds.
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

/// A native Button owns activation; the feedback joins a short tap and a held
/// press into one response without delaying or duplicating the actual action.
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
            // Capture the role before the action changes selection. Tap to
            // click and accessibility activation may skip isPressed entirely.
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
        // Release any active press tint immediately when the choice commits so
        // fast clicks never stick in a dimmed state after mouse-up.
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

/// Apply to the icon/text group, inside its stable padding and hit area.
/// Current choice: both move together. Other choice: this group stays still.
struct AppChoiceContentFeedback: ViewModifier {
    @Environment(\.appChoicePress) private var press

    func body(content: Content) -> some View {
        let engaged = press.pressed && press.wasSelected
        content
            .opacity(engaged ? 0.7 : 1)
            .animation(SpringMotion.micro, value: engaged)
    }
}

/// Other choice: only the glyph responds while held, then springs back on
/// release. No second, action-triggered bounce after the mouse is already up.
struct AppChoiceIconFeedback: ViewModifier {
    @Environment(\.appChoicePress) private var press

    func body(content: Content) -> some View {
        let engaged = press.pressed && !press.wasSelected
        content
            .opacity(engaged ? 0.6 : 1)
            .animation(SpringMotion.micro, value: engaged)
    }
}
