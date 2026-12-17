import AppKit
import SwiftUI

/// Lane identity is conveyed by its glyph, content and label. The same
/// blue always identifies the active edit, even across different lanes.
enum EditorTimelineHue: Equatable, Hashable, CaseIterable {
    case primary, subtitle, overlay, picture, animation, zoom, motion3D, cameraMotion, region, audio, soundEffect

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

    var solid: Color { EditorTheme.bodyText }
    var clipInk: Color { EditorTheme.primaryText }
    var occupancy: Color { solid.opacity(0.42) }

    func clipFill(_ emphasis: EditorTimelineClipEmphasis) -> Color {
        switch emphasis {
        case .idle: EditorTheme.chrome(self == .subtitle ? 0.070 : 0.046)
        case .hovered: EditorTheme.chrome(0.11)
        case .selected: EditorTheme.accent.opacity(0.14)
        case .editing: EditorTheme.accent.opacity(0.20)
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
        .animation(SpringMotion.fade, value: active)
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
