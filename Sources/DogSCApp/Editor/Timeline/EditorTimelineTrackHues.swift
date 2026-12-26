import AppKit
import SwiftUI

/// Lane identity is conveyed by its glyph, content and label. The same
/// blue always identifies the active edit, even across different lanes.
enum EditorTimelineHue: Equatable, Hashable, CaseIterable {
    case primary, title, subtitle, overlay, picture, animation, zoom, motion3D, cameraMotion, screenEffect, region, audio, soundEffect

    var glyph: TimelineGlyph.Kind {
        switch self {
        case .primary: .pictureTrack
        case .overlay: .layers
        case .title: .title
        case .subtitle: .caption
        case .picture: .picture
        case .animation: .spark
        case .zoom: .zoom
        case .motion3D: .cube
        case .cameraMotion: .video
        case .screenEffect: .lens
        case .region: .focus
        case .audio: .music
        case .soundEffect: .wave
        }
    }

    var solid: Color { EditorTheme.bodyText }
    var occupancy: Color { solid.opacity(0.42) }

    private enum Tone {
        static let title = SkyInk.sheetTone(0.185)
        static let picture = SkyInk.sheetTone(0.108)
        static let caption = SkyInk.sheetTone(0.079)
        static let effect = SkyInk.sheetTone(0.046)
        static let audio = SkyInk.sheetTone(0.125)
    }

    var plate: Color {
        switch self {
        case .title: Tone.title
        case .subtitle: Tone.caption
        case .primary, .overlay, .picture: Tone.picture
        case .animation, .zoom, .motion3D, .cameraMotion, .screenEffect, .region: Tone.effect
        case .audio, .soundEffect: Tone.audio
        }
    }

    func clipFill(_ emphasis: EditorTimelineClipEmphasis) -> Color {
        emphasis.active ? EditorTheme.accent : plate
    }

    static func forKind(_ kind: EditorOverlayTimelineKind, isEffect: Bool = false) -> Self {
        switch kind {
        case .subtitle: .subtitle
        case .video: .overlay
        case .sticker: .picture
        case .animation: .animation
        case .screenEffect: .screenEffect
        case .mosaic: .region
        case .audio: isEffect ? .soundEffect : .audio
        }
    }

    static func forLane(_ lane: TimelineLane) -> Self {
        switch lane.group {
        case .subtitles: .subtitle
        case .titles: .title
        case .layers: .overlay
        case .effects: lane == .screenEffects ? .screenEffect : .region
        case .audio: .audio
        }
    }
}

/// Pointer modes share the same layout and exact hit positions.
enum EditorTimelineTool: Equatable {
    case select
    case cut
    case hand
}

@MainActor
enum EditorTimelineScissorsCursor {
    /// The pointer turns into scissors while the Cut tool is active.
    static let cursor: NSCursor = {
        guard let symbol = EditorSymbolImage.image(.scissors, size: 16) else { return .crosshair }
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

/// A selected film keeps its frames unfiltered. The keyline separates
/// the blue rim from any footage, even when the image itself is blue.
struct EditorTimelineClipSelectionChrome: View {
    let cornerRadius: CGFloat
    let emphasis: EditorTimelineClipEmphasis
    let showsHandles: Bool
    var primary = false
    var hasFilm = false

    var body: some View {
        let active = emphasis.active
        let film = primary || hasFilm
        ZStack {
            if active && film {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                shape.strokeBorder(EditorTheme.accent, lineWidth: TimelineTrimGrip.rim)
                shape.inset(by: TimelineTrimGrip.rim)
                    .strokeBorder(EditorTheme.onAccentFill.opacity(0.94), lineWidth: TimelineTrimGrip.inner)
            }
            if active || (emphasis == .hovered && showsHandles) {
                GeometryReader { proxy in
                    let width = TimelineTrimGrip.outsideWidth
                    let height = showsHandles ? TimelineTrimGrip.bodyHeight(proxy.size.height)
                        : TimelineTrimGrip.outsideHeight(proxy.size.height, primary: primary)
                    let x = showsHandles ? width / 2 : -width / 2
                    Group {
                        handle(height: height, rim: film || !showsHandles || !active)
                            .position(x: x, y: proxy.size.height / 2)
                        handle(height: height, rim: film || !showsHandles || !active)
                            .position(x: proxy.size.width - x, y: proxy.size.height / 2)
                    }
                    .opacity(active ? 1 : 0.72)
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func handle(height: CGFloat, rim: Bool) -> some View {
        Capsule()
            .fill(EditorTheme.accent)
            .overlay {
                if rim {
                    Capsule().strokeBorder(EditorTheme.onAccentFill.opacity(0.92), lineWidth: TimelineTrimGrip.border)
                }
                Capsule().fill(EditorTheme.onAccentFill)
                    .frame(width: TimelineTrimGrip.lineWidth, height: TimelineTrimGrip.markHeight(height))
            }
            .frame(width: TimelineTrimGrip.outsideWidth, height: height)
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
        hasFilm: Bool = false,
        cornerRadius: CGFloat = EditorTimelineClipGeometry.corner
    ) -> some View {
        let shape = TimelineClipFace(radius: cornerRadius)
        return self
            .background(shape.fill(hue.clipFill(emphasis)))
            .clipShape(shape)
            .overlay {
                shape.fill(EditorTheme.chrome(emphasis == .hovered ? 0.065 : 0))
                    .animation(SpringMotion.contact, value: emphasis)
                EditorTimelineClipSelectionChrome(cornerRadius: cornerRadius, emphasis: emphasis,
                    showsHandles: showsHandles, hasFilm: hasFilm)
                    .padding(.horizontal, EditorTimelineClipGeometry.halfGap)
            }
    }
}

/// Inset the paint only. Preserve the whole clip for gestures and timing.
struct TimelineClipFace: Shape {
    var radius: CGFloat = EditorTimelineClipGeometry.corner

    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .path(in: EditorTimelineClipGeometry.face(rect))
    }
}

/// A range in progress has no handles until the endpoint is committed.
struct TimelineRangePreview: View {
    let hue: EditorTimelineHue

    var body: some View {
        RoundedRectangle(cornerRadius: EditorTimelineClipGeometry.corner, style: .continuous)
            .fill(hue.clipFill(.selected))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
