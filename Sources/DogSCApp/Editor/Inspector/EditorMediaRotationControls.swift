import RecorderCore
import SwiftUI

/// Presentation belongs to this occurrence, even when the same file is used
/// elsewhere. Do not turn a legacy recording into cuts until a real edit.
enum EditorMediaRotationTarget {
    case primary(UUID, fullDuration: TimeInterval? = nil)
    case video(UUID, canvasAspect: Double)

    func value(in timeline: ProjectTimeline) -> MediaRotation {
        switch self {
        case let .primary(id, _):
            return timeline.recordingSegment(id: id)?.mediaRotation ?? .init()
        case let .video(id, _):
            return timeline.videoClips.first { $0.id == id }?.mediaRotation ?? .init()
        }
    }

    func set(_ value: MediaRotation, in timeline: inout ProjectTimeline) {
        let rotation = value.nonIdentity
        switch self {
        case let .primary(id, duration):
            switch timeline.sourceSequence {
            case .fullRecording:
                guard let rotation, id == TimelineMap.fullRecordingSegmentID,
                      let duration, duration.isFinite, duration > 0 else { return }
                timeline.sourceSequence = .edited([
                    RecordingSegment(id: id, sourceStart: 0, sourceDuration: duration, mediaRotation: rotation)
                ])
            case var .edited(segments):
                guard let index = segments.firstIndex(where: { $0.id == id }),
                      segments[index].media?.motionPath == nil, segments[index].mediaRotation != rotation else { return }
                segments[index].mediaRotation = rotation
                timeline.sourceSequence = .edited(segments)
            }
        case let .video(id, canvasAspect):
            guard let index = timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
            var clip = timeline.videoClips[index]
            let aspect = clip.orientedAspect
            clip.mediaRotation = rotation
            if clip.maskShape != .circle, aspect != clip.orientedAspect, canvasAspect.isFinite, canvasAspect > 0 {
                // Preserve the occupied fraction of the canvas's limiting axis.
                // A full-width landscape should turn into a full-height portrait.
                clip.width *= max(1, aspect * canvasAspect) / max(1, clip.orientedAspect * canvasAspect)
            }
            timeline.videoClips[index] = clip
        }
    }
}

struct EditorMediaRotationControls: View {
    let editorStore: EditorStore
    let target: EditorMediaRotationTarget

    private var value: MediaRotation { target.value(in: editorStore.previewProject.timeline) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(appLocalized("旋转"))
                    .font(.appUI(size: 13))
                    .foregroundStyle(EditorTheme.secondaryText)
                if value.quarterTurns != 0 {
                    Text(verbatim: "\(value.quarterTurns == 3 ? -90 : value.quarterTurns * 90)°")
                        .font(.appUI(size: 12, weight: .medium))
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                Spacer(minLength: 0)
                turnButton(clockwise: false)
                turnButton(clockwise: true)
                Button {
                    commitTimelineEdit(editorStore, action: "重置素材旋转", scope: .project) { timeline in
                        target.set(.init(), in: &timeline)
                    }
                } label: {
                    AppLineIcon(kind: .undo, size: 14)
                }
                .disabled(value.nonIdentity == nil)
                .accessibilityIdentifier("editor.mediaRotation.reset")
                .accessibilityLabel(appLocalized("重置素材旋转"))
                .help(appLocalized("重置素材旋转"))
            }
            .buttonStyle(.editorQuiet)
            EditorTransactionalSliderRow(
                editorStore: editorStore, title: "调平",
                value: Binding(get: { value.adjustment }, set: { degrees in
                    editorStore.updateInteraction { project in
                        let turns = target.value(in: project.timeline).quarterTurns
                        target.set(.init(quarterTurns: turns, adjustment: degrees), in: &project.timeline)
                    }
                }),
                range: MediaRotation.adjustmentRange, resetValue: 0, commandScope: .project,
                format: .preciseDegrees, showsCanvasValue: true,
                onError: { editorStore.reportError?($0) }
            )
            .help(appLocalized("微调角度，自动放大画面以填满四角。"))
        }
    }

    private func turnButton(clockwise: Bool) -> some View {
        let title = clockwise ? "向右旋转 90°" : "向左旋转 90°"
        return Button {
            commitTimelineEdit(editorStore, action: title, scope: .project) { timeline in
                let old = target.value(in: timeline)
                target.set(.init(quarterTurns: old.quarterTurns + (clockwise ? 1 : -1),
                                 adjustment: old.adjustment), in: &timeline)
            }
        } label: {
            HStack(spacing: 3) {
                AppLineIcon(kind: .rotate, size: 16).scaleEffect(x: clockwise ? 1 : -1, y: 1)
                Text(verbatim: "90°")
            }
        }
        .accessibilityIdentifier(clockwise ? "editor.mediaRotation.right" : "editor.mediaRotation.left")
        .accessibilityLabel(appLocalized(title))
        .help(appLocalized(title))
    }
}
