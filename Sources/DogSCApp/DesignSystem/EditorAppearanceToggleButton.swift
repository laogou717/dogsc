import SwiftUI

/// One action at the workspace edge; the three-way System preference stays
/// in Settings. Resolve System through the effective scheme on first click.
struct EditorAppearanceToggleButton: View {
    var iconSize: CGFloat = 18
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
                .frame(width: iconSize, height: iconSize)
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
            g.translateBy(x: size.width / 2, y: size.height / 2)
            g.scaleBy(x: size.width / 20, y: size.height / 20)
            g.rotate(by: .degrees(-36 * (1 - t)))
            let face = DaylightFace.path(phase: CGFloat(t))
                .applying(CGAffineTransform(translationX: -10, y: -10))
            g.opacity = 0.18 + 0.82 * t
            g.fill(face, with: .foreground)
            g.opacity = 1
            g.stroke(face, with: .foreground, style: StrokeStyle(lineWidth: 1.76, lineJoin: .round))
            if ray > 0 {
                g.opacity = ray
                var line = Path()
                line.move(to: .init(x: 0, y: -8.8 + 1.94 * ray))
                line.addLine(to: .init(x: 0, y: -8.8))
                for _ in 0..<8 {
                    g.stroke(line, with: .foreground, style: StrokeStyle(lineWidth: 1.76, lineCap: .round))
                    g.rotate(by: .degrees(45))
                }
            }
        }
    }
}

/// The upper-right quadrant folds into the crescent. A single contour
/// keeps the tips round without cutting or compositing a second circle.
enum DaylightFace {
    nonisolated static func path(phase t: CGFloat) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat, _ nightX: CGFloat, _ nightY: CGFloat) -> CGPoint {
            CGPoint(x: x + (nightX - x) * t, y: y + (nightY - y) * t)
        }
        var p = Path()
        let start = point(10, 5.85, 9.36, 2.15)
        p.move(to: start)
        p.addCurve(to: point(14.15, 10, 17.85, 10.64),
                   control1: point(12.29, 5.85, 8.38, 7.36), control2: point(14.15, 7.71, 12.64, 11.62))
        p.addCurve(to: point(10, 14.15, 10, 17.85),
                   control1: point(14.15, 12.29, 17.48, 14.84), control2: point(12.29, 14.15, 14.18, 17.85))
        p.addCurve(to: point(5.85, 10, 2.15, 10),
                   control1: point(7.71, 14.15, 5.65, 17.85), control2: point(5.85, 12.29, 2.15, 14.35))
        p.addCurve(to: start,
                   control1: point(5.85, 7.71, 2.15, 5.82), control2: point(7.71, 5.85, 5.16, 2.52))
        p.closeSubpath()
        return p
    }
}
