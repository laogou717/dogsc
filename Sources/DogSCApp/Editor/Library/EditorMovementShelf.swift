import AppKit
import RecorderCore
import SwiftUI

extension ZoomPaceMode {
    var libraryTitle: String {
        switch self {
        case .hold: appLocalized("定格放大")
        case .slowPush: appLocalized("缓推")
        case .pullBack: appLocalized("拉远")
        }
    }
}

extension EditorStore {
    /// One zoom lane covers either the recording or an overlay. Keep
    /// the author's target, centre and exact span when switching pace.
    func zoomUnderPlayhead(at time: TimeInterval) -> ZoomAnimationClip? {
        project.timeline.zoomClips.first {
            $0.startTime <= time && time < $0.endTime
        }
    }

    func changingPace(of clip: ZoomAnimationClip, to mode: ZoomPaceMode) -> ZoomAnimationClip {
        guard clip.paceMode != mode else { return clip }
        var updated = clip
        updated.changePace(to: mode)
        // A pull-back returns within its span. Another shot may now
        // occupy part of the original exit. Keep that intent for later.
        if clip.paceMode == .pullBack,
           let next = project.zoomAnimations.lazy.filter({ $0.id != clip.id && $0.startTime >= clip.endTime })
            .map(\.startTime).min() {
            updated.preserveTransitionIntent(defaultTransition: project.motion.defaultZoomTransitionDuration)
            updated.exitDuration = min(updated.requestedExitDuration(), max(0, next - clip.endTime))
        }
        return updated
    }

    @discardableResult
    func placeMovement(_ pace: ZoomPaceMode, at time: TimeInterval,
                       in media: EditorMediaSession, duration: TimeInterval) throws -> UUID {
        if let current = zoomUnderPlayhead(at: time) {
            try replaceZoom(changingPace(of: current, to: pace), actionName: "调整缩放")
            return current.id
        }
        guard let id = try createZoom(in: media, start: time, end: time, duration: duration, pace: pace) else {
            throw MovementError.noRoom
        }
        return id
    }

    private enum MovementError: LocalizedError {
        case noRoom
        var errorDescription: String? { appLocalized("播放头附近没有空间添加缩放，请先移动播放头。") }
    }
}

/// Decode one shared, small still when the transport settles. Moving the
/// pointer between choices never starts a player or seeks the monitor.
struct EditorMovementShelf: View {
    let store: EditorStore
    let session: EditorMediaSession?
    let clock: EditorPlaybackRestingClock?
    let command: (EditorShelfCommand) -> Void

    @Environment(\.libraryPageActive) private var active
    @State private var still: NSImage?
    private struct Reference: Equatable {
        let generation: UInt64
        let time: TimeInterval
        let overlay: VideoClip?
    }

    var body: some View {
        let time = active ? clock?.time ?? 0 : 0
        let zoom = active ? store.zoomUnderPlayhead(at: time) : nil
        let current = zoom?.paceMode
        let overlay = zoom.flatMap {
            $0.target == .overlayVideo ? store.project.timeline.focusMapVideo(for: $0, at: time) : nil
        }
        let request = active ? session?.prepared.map {
            Reference(generation: $0.generation, time: time, overlay: overlay)
        } : nil
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(appLocalized("运镜方式"))
                Spacer()
                Text(appLocalized(current == nil ? "在播放头添加" : "切换当前运镜"))
                    .lineLimit(1)
            }
            .font(EditorTypography.caption)
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 5).padding(.bottom, 2)
            ForEach([ZoomPaceMode.slowPush, .pullBack, .hold]) { choice in
                MovementChoice(mode: choice, selected: current == choice, inserting: current == nil, still: still) {
                    command(.movement(choice))
                }
            }
        }
        .padding(.bottom, 6)
        .task(id: request) {
            guard let request, let session else {
                still = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(55))
            guard !Task.isCancelled else { return }
            let frame = await session.thumbnail(atOutputTime: request.time, overlay: request.overlay,
                                                maximumSize: CGSize(width: 432, height: 272))
            guard !Task.isCancelled else { return }
            still = frame.map { NSImage(cgImage: $0, size: .zero) }
        }
    }
}

private struct MovementChoice: View {
    let mode: ZoomPaceMode
    let selected: Bool
    let inserting: Bool
    let still: NSImage?
    let choose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let close = mode == .pullBack ? !hovered : hovered
        Button(action: choose) {
            HStack(spacing: 12) {
                EditorTheme.controlWell
                    .frame(width: 77, height: 57)
                    .overlay {
                        if let still {
                            Image(nsImage: still).resizable().scaledToFill()
                                .scaleEffect(close ? 1.53 : 1)
                                .animation(reduceMotion ? nil : .easeInOut(duration: mode == .hold ? 0.19 : 0.62),
                                           value: close)
                        } else {
                            AppLineIcon(kind: .zoom, size: 20).foregroundStyle(EditorTheme.tertiaryText)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                Text(mode.libraryTitle).font(EditorTypography.controlLabel)
                    .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.primaryText)
                Spacer(minLength: 0)
                if selected || inserting || hovered {
                    AppLineIcon(kind: selected ? .check : inserting ? .plus : .arrowRight, size: 14)
                        .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
                        .padding(.trailing, 5)
                }
            }
            .padding(8)
            .background(selected ? EditorTheme.selectionWash : EditorTheme.cardFill,
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovered = $0 }
        .onDrag { EditorMediaDrag.provider(for: .movement(mode)) }
    }
}
