import Observation
import SwiftUI

// MARK: - Page arrival

extension AnyTransition {
    /// Only the scrollable controls travel. The title and edit scope stay
    /// anchored, and reversing navigation doesn't leave two readable pages.
    static func editorSubpage(returning: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion, !SpringMotion.reducesMotion else { return .identity }
        let shift: CGFloat = returning ? -10 : 14
        return .asymmetric(
            insertion: .offset(x: shift).combined(with: .opacity)
                .animation(SpringMotion.panel ?? .linear(duration: 0)),
            removal: .opacity.animation(.easeOut(duration: 0.065))
        )
    }
}

// MARK: - Live readout on the canvas

/// While a knob, slider or curve node is being moved, the canvas itself says
/// what is changing: the frame corners draw in and a small readout appears.
/// The inspector controls post here; the stage draws it.
@MainActor
@Observable
final class EditorConsoleHUD {
    static let shared = EditorConsoleHUD()

    private(set) var label = ""
    private(set) var value = ""
    private(set) var isActive = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?

    func show(title: String, text: String) { show(label: title, value: text) }

    func show(label: String, value: String) {
        self.label = label
        self.value = value
        isActive = true
        scheduleHide(after: 1.6)
    }

    /// The gesture ended: keep the readout a moment so the final value can
    /// be read, then let it go.
    func release() { scheduleHide(after: 0.9) }

    private func scheduleHide(after seconds: Double) {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.isActive = false
        }
    }
}

struct EditorConsoleHUDOverlay: View {
    private var hud = EditorConsoleHUD.shared
    var color: Color = .white

    var body: some View {
        EditorCanvasPill {
            Text(appLocalized(hud.label))
                .foregroundStyle(Color.white.opacity(0.7))
            Text(hud.value)
                .font(.appUI(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
        }
        .opacity(hud.isActive ? 1 : 0)
        .animation(SpringMotion.fade, value: hud.isActive)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 12)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The one notice shape on the canvas: a small opaque dark plate, top
/// centre. Readouts, undo notes and the crop hint all use it.
struct EditorCanvasPill<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) { content() }
            .font(.appUI(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Color(white: 0.1).opacity(0.86),
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .fixedSize()
    }
}
