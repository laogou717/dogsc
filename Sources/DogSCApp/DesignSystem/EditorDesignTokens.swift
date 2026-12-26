import AppKit
import SwiftUI

/// The same adaptive sRGB inks drive native windows, layer-backed controls
/// and SwiftUI. Keep footage, authored colours and the identity artwork out
/// of the interface palette. Resolve to CGColor in the owning view's appearance.
enum SkyInk {
    static let page      = pair(0xF2F2F2, 0x0A0A0A)
    private static let lightSheet = rgb(0xFCFCFC), darkSheet = rgb(0x141414)
    private static let lightRaised = rgb(0xFFFFFF)
    private static let lightTitle = rgb(0x181C24), darkTitle = rgb(0xF4F6F9)
    static let sheet     = adaptive(lightSheet, darkSheet)
    // Permanent tools keep their white backing in light mode. In dark mode
    // they sit flush with the panels, leaving the lighter ink for cards.
    static let tools     = adaptive(lightRaised, darkSheet)
    static let raised    = adaptive(lightRaised, rgb(0x222222))
    static let inset     = pair(0xEBEBEB, 0x090909)
    static let title     = adaptive(lightTitle, darkTitle)
    static let body      = pair(0x3C424B, 0xCFD4DB)
    static let secondary = pair(0x5B626D, 0xAAB2BD)
    static let mark      = pair(0x68717D, 0x939DAA)
    static let action    = pair(0x155FC5, 0x88C3FF)
    static let inverse   = pair(0xFFFFFF, 0x09182F)
    static let signal    = pair(0xB6352C, 0xFF9388)
    static let focus     = pair(0x0953AD, 0x86C4FF)

    static func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    static func adaptive(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func pair(_ light: UInt32, _ dark: UInt32) -> NSColor {
        adaptive(rgb(light), rgb(dark))
    }

    /// Opaque tones stay constant across row separators and overlapping
    /// clips. Mix just once per tone, including the higher night contrast.
    static func sheetTone(_ amount: CGFloat) -> Color {
        let day = lightSheet.blended(withFraction: amount, of: lightTitle) ?? lightSheet
        let night = darkSheet.blended(withFraction: amount * 1.3, of: darkTitle) ?? darkSheet
        return Color(nsColor: adaptive(day, night))
    }

    static func shadow(_ day: CGFloat, _ night: CGFloat) -> Color {
        Color(nsColor: adaptive(.black.withAlphaComponent(day), .black.withAlphaComponent(night)))
    }
}

public enum EditorTheme {
    public static let backgroundDeep = Color(nsColor: SkyInk.page)
    public static let panelSurface = Color(nsColor: SkyInk.sheet)
    static let toolSurface = Color(nsColor: SkyInk.tools)
    public static let panelRaised = Color(nsColor: SkyInk.raised)
    static let chromeBar = panelSurface
    static let stage = backgroundDeep

    public static let accent = Color(nsColor: SkyInk.action)
    public static let onAccentFill = Color(nsColor: SkyInk.inverse)
    static let focus = Color(nsColor: SkyInk.focus)
    static let primaryText = Color(nsColor: SkyInk.title)
    static let bodyText = Color(nsColor: SkyInk.body)
    static let secondaryText = Color(nsColor: SkyInk.secondary)
    static let tertiaryText = Color(nsColor: SkyInk.mark)
    static let destructiveText = Color(nsColor: SkyInk.signal)
    public static let mediaAccent = Color.white
    public static let success = focus
    public static let recording = accent
    public static let selectionTint = accent
    public static let selectionWash = accent.opacity(0.10)
    public static let hairline = chrome(0.10)
    public static let controlWell = chrome(0.058)
    // Recesses need an absolute tone in both appearances, including on floating panels.
    static let inset = Color(nsColor: SkyInk.inset)
    public static let segmentThumb = panelRaised
    static let groupSurface = chrome(0.035)
    static let cardFill = chrome(0.045)
    static let sliderRail = chrome(0.14)
    static let sliderInk = accent
    static let sliderThumb = Color.white
    static let islandOutline = hairline
    static let contactShadow = SkyInk.shadow(0.08, 0.5)
    public static let softShadow = SkyInk.shadow(0.12, 0.45)

    public static func chrome(_ opacity: Double = 1) -> Color {
        primaryText.opacity(opacity)
    }
}

enum EditorStateWash {
    static let hover: Double = 0.07
    static let open: Double = 0.1
    static let pressed: Double = 0.12
}

/// Editor text uses five sizes: 10 micro (badges, axes), 11 caption,
/// 12 label, 13 body, and headings from 14 up. Values use monospaced digits.
enum EditorTypography {
    /// Inspector page titles: the largest type in the panels.
    static var display: Font { .appUI(size: 20, weight: .semibold) }
    static var pageTitle: Font { .appUI(size: 15, weight: .semibold) }
    static var sectionTitle: Font { .appUI(size: 13, weight: .semibold) }
    static var controlLabel: Font { .appUI(size: 12, weight: .medium) }
    static var controlValue: Font { .appUI(size: 12, weight: .medium).monospacedDigit() }
    static var helper: Font { .appUI(size: 11) }
    static var caption: Font { .appUI(size: 11, weight: .medium) }
    /// Small section captions: quiet, never competing with values.
    static var eyebrow: Font { .appUI(size: 11, weight: .medium) }
}

enum EditorInterfaceSpacing {
    static let inspectorInset: CGFloat = 16
    static let sectionGap: CGFloat = 16
    static let controlGap: CGFloat = 8
    /// Content inset inside a settings-style tile.
    static let tileInset: CGFloat = 12
}

/// Radii describe nesting roles rather than individual screens. Small controls
/// sit inside groups; only detached workspace surfaces carry the largest curve.
enum EditorInterfaceRadius {
    static let mark: CGFloat = 4
    static let compact: CGFloat = 6
    static let control: CGFloat = 9
    static let group: CGFloat = 12
    static let row: CGFloat = 9
    static let card: CGFloat = 12
    static let floating: CGFloat = 20
    /// Settings-style tiles holding a group of controls.
    static let tile: CGFloat = 12
}

enum EditorInterfaceHeight {
    static let inline: CGFloat = 24
    static let compact: CGFloat = 28
    static let selection: CGFloat = 28
    static let toolbar: CGFloat = 32
}

// MARK: - Product Motion

/// Shared defaults for editor feedback. Direct manipulation tracks input
/// without waiting for a presentation animation to settle.
public enum SpringMotion {
    static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private static func spring(_ response: Double, _ damping: Double) -> Animation? {
        reducesMotion ? nil : .interactiveSpring(response: response, dampingFraction: damping, blendDuration: 0.052)
    }

    public static var micro: Animation { contact ?? .linear(duration: 0) }
    static var contact: Animation? { spring(0.13, 0.98) }
    public static var snappy: Animation? { spring(0.245, 0.815) }
    public static var standard: Animation? { spring(0.315, 0.875) }
    static var envelope: Animation? { spring(0.423, 0.90) }
    static var wash: Animation? {
        reducesMotion ? nil : .timingCurve(0.28, 0.86, 0.22, 1, duration: 0.225)
    }
    static var progress: Animation? { reducesMotion ? nil : .linear(duration: 0.16) }
    public static var panel: Animation? { standard }
    /// The workspace samples this curve directly when changing aspect ratio.
    static let canvasMorphDuration: TimeInterval = 0.22
    static let canvasMorphCurve = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.2, y: 0),
        endControlPoint: UnitPoint(x: 0, y: 1)
    )
    /// Content and notices fading in.
    public static var fade: Animation? {
        reducesMotion ? nil : .timingCurve(0.22, 0.75, 0.24, 1, duration: 0.146)
    }

    public static var interactive: Animation? { snappy }
    public static var settle: Animation? { standard }
    public static var hover: Animation { micro }
    public static var lift: Animation? { standard }
}

// MARK: - Shared finishes

/// The current choice rises just above the common recessed track.
struct EditorRaisedThumb<S: InsettableShape>: View {
    let shape: S
    var fill: Color = EditorTheme.segmentThumb
    var elevated = true

    var body: some View {
        shape
            .fill(fill)
            .overlay { shape.strokeBorder(EditorTheme.chrome(elevated ? 0.055 : 0), lineWidth: 0.65) }
            .shadow(color: elevated ? EditorTheme.softShadow : .clear, radius: 1.65, y: 0.8)
            .allowsHitTesting(false)
    }
}

/// A short fading rule: strong in the middle, gone at both ends.
struct EditorFadingHairline: View {
    var axis: Axis = .horizontal
    var opacity: Double = 0.08

    var body: some View {
        let gradient = LinearGradient(
            stops: [
                .init(color: EditorTheme.chrome(0), location: 0),
                .init(color: EditorTheme.chrome(opacity), location: 0.18),
                .init(color: EditorTheme.chrome(opacity), location: 0.82),
                .init(color: EditorTheme.chrome(0), location: 1)
            ],
            startPoint: axis == .horizontal ? .leading : .top,
            endPoint: axis == .horizontal ? .trailing : .bottom
        )
        Rectangle()
            .fill(gradient)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
