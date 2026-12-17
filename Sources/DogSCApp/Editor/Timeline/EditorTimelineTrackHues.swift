import AppKit
import SwiftUI

/// Each track has a distinct ink and paper pair for both appearances. These
/// values are independent of the sidebar palette and resolved once per hue.
enum EditorTimelineHue: Equatable, Hashable, CaseIterable {
    case primary, subtitle, overlay, picture, animation, zoom, motion3D, cameraMotion, region, audio, soundEffect

    private var colors: (ink: UInt32, fill: UInt32, darkInk: UInt32, darkFill: UInt32) {
        switch self {
        case .primary:      (0x436A8C, 0xDFE8ED, 0xADCADF, 0x314456)
        case .subtitle:     (0x475770, 0xE8EBF1, 0xC5D1E7, 0x343C4A)
        case .overlay:      (0x765AA6, 0xECE6F6, 0xC6A9FF, 0x40334F)
        case .picture:      (0x95639D, 0xF1E7F2, 0xE4ACEC, 0x4A364D)
        case .animation:    (0x7756A5, 0xEFE7F8, 0xC9ACFF, 0x403351)
        case .zoom:         (0x60794C, 0xE6ECDF, 0xBBD899, 0x36432E)
        case .motion3D:     (0x977039, 0xF4EADA, 0xEFC789, 0x483D2E)
        case .cameraMotion: (0xA35767, 0xF6E5E9, 0xF1ACB9, 0x4E353F)
        case .region:       (0x237B6F, 0xDCEFE9, 0x81D4C3, 0x26443E)
        case .audio:        (0x386EA1, 0xDEEBFA, 0xA2C9FB, 0x2C4259)
        case .soundEffect:  (0x347E93, 0xE0EFF4, 0x8AD3E1, 0x2C4650)
        }
    }

    var glyph: TimelineGlyph.Kind {
        switch self {
        case .primary, .overlay: .video
        case .subtitle: .caption
        case .picture: .picture
        case .animation: .spark
        case .zoom: .zoom
        case .motion3D: .cube
        case .cameraMotion: .motion
        case .region: .focus
        case .audio: .music
        case .soundEffect: .wave
        }
    }

    private struct Palette {
        let solid, idle, hovered, selected, editing: Color
    }

    private static let palettes: [Self: Palette] = Dictionary(
        uniqueKeysWithValues: Self.allCases.map { hue in
            func rgb(_ hex: UInt32) -> NSColor {
                NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                        blue: CGFloat(hex & 255) / 255, alpha: 1)
            }
            let pair = hue.colors
            func dynamic(_ fraction: CGFloat) -> Color {
                let light = rgb(pair.fill).blended(withFraction: fraction, of: rgb(pair.ink)) ?? rgb(pair.ink)
                let dark = rgb(pair.darkFill).blended(withFraction: fraction, of: rgb(pair.darkInk)) ?? rgb(pair.darkInk)
                return Color(nsColor: NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                })
            }
            return (hue, Palette(solid: dynamic(1), idle: dynamic(0), hovered: dynamic(0.065),
                                 selected: dynamic(0.13), editing: dynamic(0.19)))
        }
    )

    private var palette: Palette { Self.palettes[self]! }
    var solid: Color { palette.solid }
    var clipInk: Color { palette.solid }
    var occupancy: Color { solid.opacity(0.4) }

    func clipFill(_ emphasis: EditorTimelineClipEmphasis) -> Color {
        switch emphasis {
        case .idle: palette.idle
        case .hovered: palette.hovered
        case .selected: palette.selected
        case .editing: palette.editing
        }
    }

    static func forKind(_ kind: EditorOverlayTimelineKind, isEffect: Bool = false) -> Self {
        switch kind {
        case .subtitle: .subtitle
        case .video: .overlay
        case .sticker: .picture
        case .animation: .animation
        case .mosaic: .region
        case .audio: isEffect ? .soundEffect : .audio
        }
    }

    static func forLane(_ lane: TimelineLane) -> Self {
        switch lane.group {
        case .subtitles: .subtitle
        case .layers: .overlay
        case .effects: .region
        case .audio: .audio
        }
    }
}

/// The two timeline tools: Select (A) and Cut (B).
enum EditorTimelineTool: Equatable {
    case select
    case cut
}

@MainActor
enum EditorTimelineScissorsCursor {
    /// The pointer turns into scissors while the Cut tool is active.
    static let cursor: NSCursor = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        guard let symbol = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return .crosshair }
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            // Match the editor's selection and cut-guide accent.
            let inset = rect.insetBy(dx: 3, dy: 3)
            for offset in [CGPoint(x: -1, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: -1), CGPoint(x: 0, y: 1)] {
                Self.tinted(symbol, .white).draw(in: inset.offsetBy(dx: offset.x, dy: offset.y))
            }
            Self.tinted(symbol, NSColor(EditorTheme.accent)).draw(in: inset)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 11, y: 11))
    }()

    private static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return tinted
    }
}

/// Selection never changes a clip's proposal or scales its contents. The
/// bottom edge carries the ink. Short clips keep the centre free to move.
struct EditorTimelineClipSelectionChrome: View {
    let cornerRadius: CGFloat
    let emphasis: EditorTimelineClipEmphasis
    let showsHandles: Bool
    var tint: Color = EditorTheme.accent
    var primary = false

    private var active: Bool { emphasis == .selected || emphasis == .editing }

    var body: some View {
        ZStack(alignment: .bottom) {
            if active {
                Capsule().fill(tint)
                    .frame(height: primary ? 2.5 : 1.75)
                    .padding(.horizontal, showsHandles ? cornerRadius * 0.5 : 0)
                    .transition(.opacity)
            }
            if active || (emphasis == .hovered && showsHandles) {
                GeometryReader { proxy in
                    let width: CGFloat = showsHandles ? (primary ? 8 : 6) : 6
                    let inset: CGFloat = showsHandles ? 2 : -TimelineTrimGrip.outsideWidth
                    let height = showsHandles ? proxy.size.height * (primary ? 0.44 : 0.68)
                        : TimelineTrimGrip.outsideHeight(proxy.size.height, primary: primary)
                    let x = inset + width / 2
                    Group {
                        handle(width: width, height: height)
                            .position(x: x, y: proxy.size.height / 2)
                        handle(width: width, height: height)
                            .position(x: proxy.size.width - x, y: proxy.size.height / 2)
                    }
                    .opacity(active ? 1 : 0.68)
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(RecorderMotion.reduces ? nil : .easeOut(duration: 0.11), value: active)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func handle(width: CGFloat, height: CGFloat) -> some View {
        let outside = !showsHandles
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(outside ? tint : EditorTheme.panelRaised.opacity(0.97))
            .shadow(color: .black.opacity(primary ? 0.26 : 0.12), radius: 1.5, y: 0.75)
            .overlay {
                Capsule().fill(outside ? .white : primary ? EditorTheme.primaryText : tint)
                    .frame(width: primary ? 2 : 1.5, height: height * 0.48)
            }
            .frame(width: width, height: height)
    }
}

extension View {
    /// Paint stays inside the authored time range, even at very high zoom.
    func editorTimelineHueClip(
        _ hue: EditorTimelineHue,
        emphasis: EditorTimelineClipEmphasis,
        width: CGFloat,
        cornerRadius: CGFloat = 6
    ) -> some View {
        editorTimelineHueClip(hue, emphasis: emphasis,
            showsHandles: width >= TimelineTrimGrip.minimumInsideWidth, cornerRadius: cornerRadius)
    }

    func editorTimelineHueClip(
        _ hue: EditorTimelineHue,
        emphasis: EditorTimelineClipEmphasis,
        showsHandles: Bool,
        cornerRadius: CGFloat = 6
    ) -> some View {
        background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(hue.clipFill(emphasis))
                .padding(.horizontal, 0.75)
                .animation(RecorderMotion.reduces ? nil : .easeOut(duration: 0.14), value: emphasis)
        }
        .overlay {
            EditorTimelineClipSelectionChrome(cornerRadius: cornerRadius, emphasis: emphasis,
                showsHandles: showsHandles, tint: hue.solid)
        }
    }
}

/// A drawn range shares the selected clip's ink and baseline, but has no
/// handles of its own while the user is still dragging out the endpoint.
struct TimelineRangePreview: View {
    let hue: EditorTimelineHue

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(hue.clipFill(.selected))
            .overlay(alignment: .bottom) {
                Capsule().fill(hue.solid).frame(height: 2).padding(.horizontal, 2)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
