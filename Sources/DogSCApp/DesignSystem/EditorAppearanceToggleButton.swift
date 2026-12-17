import SwiftUI

/// One action at the workspace edge; the three-way System preference stays
/// in Settings. Resolve System through the effective scheme on first click.
struct EditorAppearanceToggleButton: View {
    @AppStorage(AppPreferences.appearancePreferenceKey)
    private var preference = AppAppearancePreference.dark
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var isDark: Bool { colorScheme == .dark }
    private var actionTitle: String {
        appLocalized(isDark ? "切换为浅色外观" : "切换为深色外观")
    }

    var body: some View {
        Button {
            preference = isDark ? .light : .dark
            AppPreferences.applyAppearancePreferenceToOpenWindows()
        } label: {
            SkyDaylight(phase: isDark ? 1 : 0)
                .frame(width: 18, height: 18)
                .foregroundStyle(EditorTheme.bodyText)
                .animation(reducesMotion ? nil : SpringMotion.envelope, value: isDark)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .help(actionTitle)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("界面外观")
        .accessibilityValue(appLocalized(isDark ? "深色" : "浅色"))
        .accessibilityHint(actionTitle)
        .accessibilityIdentifier("editor.appearance")
    }
}

struct SkyDaylight: View, Animatable {
    nonisolated var phase: Double
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    var body: some View {
        Canvas { g, size in
            let t = min(1, max(0, phase))
            let ray = max(0, 1 - t * 1.65)
            let radius = 3.45 + t * 3.43
            g.translateBy(x: size.width / 2, y: size.height / 2)
            g.scaleBy(x: size.width / 18, y: size.height / 18)
            g.rotate(by: .degrees(-36 * (1 - t)))
            let disk = Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
            g.drawLayer { layer in
                layer.stroke(disk, with: .foreground, lineWidth: 1.55)
                if t > 0 {
                    layer.opacity = min(1, t * 1.75)
                    layer.fill(disk, with: .foreground)
                    layer.opacity = 1
                    layer.blendMode = .destinationOut
                    let distance = 10.6 - 7.9 * t
                    layer.fill(
                        Path(
                            ellipseIn: CGRect(
                                x: distance - 6.4, y: -distance - 6.4,
                                width: 12.8, height: 12.8)), with: .foreground)
                }
            }
            if ray > 0 {
                g.opacity = ray
                var line = Path()
                line.move(to: .init(x: 0, y: -radius - 1.32 * ray - 1.43))
                line.addLine(to: .init(x: 0, y: -radius - 3.9 * ray - 0.67))
                for _ in 0..<8 {
                    g.stroke(line, with: .foreground, style: StrokeStyle(lineWidth: 1.48, lineCap: .round))
                    g.rotate(by: .degrees(45))
                }
            }
        }
    }
}
