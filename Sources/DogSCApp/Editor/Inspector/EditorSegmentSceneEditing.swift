import Foundation
import RecorderCore

extension EditorStore {
    static func storingSceneEdit(_ presented: RecorderProject, in baseline: RecorderProject,
                                 segmentID: UUID) -> RecorderProject {
        var result = presented
        let previous = baseline.timeline.recordingSegment(id: segmentID)?.sceneStyle
        let style = SegmentSceneStyle(project: presented, presetID: previous?.presetID, presetName: previous?.presetName)
        result.canvas = baseline.canvas
        result.canvas.aspectRatio = presented.canvas.aspectRatio
        result.canvas.customAspectRatio = presented.canvas.customAspectRatio
        result.camera = baseline.camera
        result.cursorStyle = baseline.cursorStyle
        result.motion = baseline.motion
        result.setSceneStyle(style, forSegmentID: segmentID)
        if let media = baseline.timeline.recordingSegment(id: segmentID)?.media,
           case var .edited(segments) = result.timeline.sourceSequence,
           let index = segments.firstIndex(where: { $0.id == segmentID }) {
            segments[index].media?.usesFrameStyle = media.usesFrameStyle
            result.timeline.sourceSequence = .edited(segments)
        }
        return result
    }

    func clearSceneStyle(forSegmentID id: UUID, actionName: String) throws {
        guard case var .edited(segments) = project.timeline.sourceSequence,
              let index = segments.firstIndex(where: { $0.id == id }),
              segments[index].sceneStyle != nil else { return }
        segments[index].sceneStyle = nil
        var timeline = project.timeline
        timeline.sourceSequence = .edited(segments)
        try replaceTimeline(with: timeline, actionName: actionName)
    }
}

extension EditorInspectorView {
    var sceneEditingCandidateID: UUID? {
        let project = editorStore.previewProject
        let id: UUID?
        if case let .primarySegment(selected) = editorStore.selection {
            id = selected
        } else {
            id = project.timeline.recordingSegment(atOutputTime: playbackTime)?.id
        }
        guard let id, project.timeline.recordingSegment(id: id) != nil else { return nil }
        return id
    }
}

@MainActor
extension CanvasPreview {
    func beginSceneCanvasInteraction(scope: EditorCanvasEditScope, operation: EditorCanvasInteractionOperation) -> Bool {
        let segment = project.timeline.recordingSegment(atOutputTime: playbackController.latestOutputTime)
        editorStore.sceneEditingSegmentID = segment?.id
        return editorStore.beginCanvasInteraction(scope: scope, operation: operation)
    }
}

enum EditorSceneStyleSpread: Equatable {
    case recording
    case programme
}

extension EditorStore {
    func spreadSceneStyle(ofSegmentID id: UUID, to spread: EditorSceneStyleSpread,
                          actionName: String) throws {
        guard case var .edited(segments) = project.timeline.sourceSequence,
              let index = segments.firstIndex(where: { $0.id == id }),
              segments[index].media == nil else { return }
        var result = project
        switch spread {
        case .recording:
            let style = segments[index].sceneStyle
            let sourceID = segments[index].resolvedSourceID
            for other in segments.indices
            where segments[other].media == nil && segments[other].resolvedSourceID == sourceID {
                segments[other].sceneStyle = style
            }
        case .programme:
            let resolved = project.sceneProject(forSegmentID: id)
            result.canvas = resolved.canvas
            result.canvas.aspectRatio = project.canvas.aspectRatio
            result.canvas.customAspectRatio = project.canvas.customAspectRatio
            result.canvas.crop = project.canvas.crop
            result.camera = resolved.camera
            result.cursorStyle = resolved.cursorStyle
            result.motion = resolved.motion
            for other in segments.indices where segments[other].media == nil {
                segments[other].sceneStyle = nil
            }
            for source in result.additionalSources.indices {
                result.additionalSources[source].screenAppearance = nil
            }
        }
        result.timeline.sourceSequence = .edited(segments)
        try replaceProject(with: result, actionName: actionName)
    }

    func spreadSegmentCropToRecording(segmentID: UUID, actionName: String) throws {
        guard case var .edited(segments) = project.timeline.sourceSequence,
              let index = segments.firstIndex(where: { $0.id == segmentID }),
              segments[index].media == nil, let crop = segments[index].crop else { return }
        let sourceID = segments[index].resolvedSourceID
        var result = project
        result.setCrop(crop.clamped(), for: sourceID)
        for other in segments.indices
        where segments[other].media == nil && segments[other].resolvedSourceID == sourceID {
            segments[other].crop = nil
        }
        result.timeline.sourceSequence = .edited(segments)
        try replaceProject(with: result, actionName: actionName)
    }
}
