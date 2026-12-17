import AppKit
import AVKit
import Combine
import QuartzCore
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    /// Sent synchronously before the editor handles a user-initiated Space
    /// transport command. Timeline tools use it to release transient editing
    /// state so a selected control cannot keep ownership of playback.
    static let editorWillTogglePlaybackFromSpace = Notification.Name(
        "cn.laogou.dogsc.editor-will-toggle-playback-from-space"
    )
}

struct EditorLiveAudioMixState: Equatable {
    let audio: AudioStyle
    let primarySegmentAudioOverrides: [UUID: PrimarySegmentAudioOverrides]
    let externalClips: [AudioClip]
    let speech: [OverlayTiming]

    init(project: RecorderProject) {
        audio = project.audio
        primarySegmentAudioOverrides = project.timeline.primarySegmentAudioOverrides
        externalClips = project.timeline.programAudioClips(audio: project.audio)
        speech = project.timeline.audioClips.contains(where: \.ducksUnderSpeech)
            ? project.timeline.subtitleCues.map(\.timing)
            : []
    }
}

enum EditorInspectorRouting {
    static func tab(for selection: EditorSelection?) -> InspectorTab {
        switch selection {
        case .canvas, .screen, .crop,
             .mosaic, .sticker, .animation, .subtitle, .videoClip, nil: return .frame
        case .audioClip: return .audio
        case .primarySegment: return .frame
        case .zoomTrack, .zoom, .screenMotionTrack, .screenMotion: return .zoom
        case .cursor: return .cursor
        case .camera, .cameraMotion: return .camera
        case .audio: return .audio
        }
    }

    /// A primary clip is often selected only to move the editing cursor to the
    /// next piece of content. Keep the inspector task the user explicitly chose
    /// (audio, cursor, camera, motion or opening) instead of treating
    /// every primary-clip click as a request to open the frame inspector.
    static func explicitTabAfterSelectionChange(
        _ selection: EditorSelection?,
        current: InspectorTab?
    ) -> InspectorTab? {
        if case .primarySegment = selection {
            return .frame
        }
        guard let current else { return nil }
        if selection == .canvas,
           current == .opening {
            return current
        }
        return tab(for: selection) == current ? current : nil
    }
}

struct EditorPlaybackInstallIdentity: Equatable {
    let lifecycle: EditorMediaSessionLifecycle
    let packageURL: URL?
    let cameraTimingRevision: UInt64
    let normalizesAudioLoudness: Bool
}

/// The inspector is a workspace pane, not fixed chrome. Mirroring the
/// timeline lane sizing (PRE-033): the drag writes only memory, mouse-up
/// persists, double-click restores the default.
enum EditorInspectorSizing {
    static let defaultContentWidth: CGFloat = 360
    static let minimumContentWidth: CGFloat = 320
    static let maximumContentWidth: CGFloat = 480

    static func clampedContentWidth(_ proposed: CGFloat) -> CGFloat {
        min(max(proposed.isFinite ? proposed : defaultContentWidth,
                minimumContentWidth),
            maximumContentWidth)
    }
}

struct EditorToolbarIconSurface: View {
    let systemName: String
    var isActive = false
    var body: some View {
        Group {
            // Toolbar actions share the recorder's hand-drawn stroke family;
            // anything without a drawn counterpart keeps its system symbol.
            if let kind = Self.lineIcon(for: systemName) {
                AppLineIcon(kind: kind, size: 16)
            } else {
                EditorSymbol(systemName, size: 18).font(.appUI(size: 13, weight: .regular))
            }
        }
        .foregroundStyle(isActive ? EditorTheme.primaryText : EditorTheme.secondaryText)
        .frame(width: 28, height: 28)
        .background(isActive ? EditorTheme.selectionWash : .clear,
                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
    }

    static func lineIcon(for systemName: String) -> AppLineIcon.Kind? {
        EditorSymbolCatalog.kind(for: systemName)
    }
}

/// The one solid action on the editor's top edge: an ink capsule with an
/// inverted label. Hover only lifts its tone; press settles it slightly.
struct EditorPrimaryPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Pill(configuration: configuration) }

    private struct Pill: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false
        var body: some View {
            let pressed = configuration.isPressed && isEnabled
            configuration.label
                .font(.appUI(size: 13, weight: .semibold))
                .foregroundStyle(EditorTheme.onAccentFill)
                .padding(.horizontal, 16)
                .frame(height: 32)
                // The window's one accent-filled action.
                .background(EditorTheme.accent,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(pressed ? 0.14 : hovered && isEnabled ? 0.07 : 0)))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovered = $0 }
                .animation(SpringMotion.micro, value: pressed)
                .animation(SpringMotion.micro, value: hovered)
        }
    }
}

struct EditorToolbarControlSurface<Content: View>: View {
    let accessibilityTitle: String
    var isActive = false
    @ViewBuilder let content: () -> Content
    var body: some View {
        content()
            .font(.appUI(size: 12, weight: .medium))
            .foregroundStyle(isActive ? EditorTheme.primaryText : EditorTheme.secondaryText)
            .padding(.horizontal, 8).frame(height: 28)
            .background(isActive ? EditorTheme.selectionWash : .clear,
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(appLocalized(accessibilityTitle))
    }
}

enum EditorChromeMetrics {
    static let titleBarHeight: CGFloat = 44
}

enum EditorCanvasBarMetrics {
    /// 编辑器第二版 · 监视器: a 44-high transport row under a 3-pt progress
    /// line, 12 apart from the picture and from each other.
    static let height: CGFloat = 44
    static let progressHitHeight: CGFloat = 15
    static let gap: CGFloat = 6
}

/// The transport row's quiet button (`.tbtn`): transparent, 30 high, 13-pt
/// label in secondary ink; hover lays a light wash and lifts it to ink.
struct EditorMonitorBarButtonSurface<Content: View>: View {
    let accessibilityTitle: String
    var isActive = false
    var iconOnly = false
    @ViewBuilder let content: () -> Content
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        let lit = (hovered && isEnabled) || isActive
        content()
            .font(.appUI(size: 13, weight: .medium))
            .foregroundStyle(lit ? EditorTheme.primaryText : EditorTheme.secondaryText)
            .padding(.horizontal, iconOnly ? 0 : 9)
            .frame(width: iconOnly ? 30 : nil, height: 30)
            .background(EditorTheme.chrome(lit ? 0.045 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
            .animation(SpringMotion.micro, value: hovered)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(appLocalized(accessibilityTitle))
    }
}

/// Preview quality as a two-way switch, visible without opening a menu.
struct EditorPreviewQualityToggle: View {
    @Binding var mode: EditorPreviewResolutionMode
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 0) {
            ForEach([EditorPreviewResolutionMode.low, .full]) { option in
                let selected = mode == option
                Button {
                    withAnimation(SpringMotion.snappy) { mode = option }
                } label: {
                    Text(option.label)
                        .font(.appUI(size: 13, weight: .medium))
                        .foregroundStyle(selected ? EditorTheme.primaryText : EditorTheme.secondaryText)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(EditorTheme.segmentThumb)
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(EditorTheme.hairline, lineWidth: 0.5))
                                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                                    .matchedGeometryEffect(id: "quality", in: thumb)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7, showsHover: !selected))
                .help(option.detail)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized("预览质量"))
    }
}

/// The transport's play disc presses down slightly (`.play:active`), with a
/// round focus ring and no hover wash.
struct EditorMonitorPlayButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        var body: some View {
            configuration.label
                .contentShape(Circle())
                .appKeyboardFocus(in: Circle())
                .scaleEffect(configuration.isPressed && isEnabled ? 0.94 : 1)
                .opacity(isEnabled ? 1 : 0.48)
                .animation(SpringMotion.micro, value: configuration.isPressed)
        }
    }
}

/// A short vertical rule between toolbar groups.
struct EditorToolbarDivider: View {
    var body: some View {
        Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 16).padding(.horizontal, 6)
            .accessibilityHidden(true)
    }
}


struct EditorUndoToast: Equatable {
    let id: Int
    let isRedo: Bool
    let actionName: String
}

/// The chip shown at the top of the canvas after ⌘Z / ⇧⌘Z.
struct EditorUndoToastView: View {
    let toast: EditorUndoToast

    var body: some View {
        EditorCanvasPill {
            AppLineIcon(kind: toast.isRedo ? .redo : .undo, size: 13)
            Text(appLocalized(toast.isRedo ? "重做" : "撤销"))
                .fontWeight(.semibold)
            if !toast.actionName.isEmpty {
                Text(appLocalized(toast.actionName))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
