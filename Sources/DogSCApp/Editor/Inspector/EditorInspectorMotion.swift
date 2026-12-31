import Observation
import SwiftUI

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
