import AppKit
import Foundation
import RecorderCore

@MainActor
extension EditorStore {
    /// The output shape belongs to the programme. Never round-trip these
    /// two fields through a resolved scene: that would create (or overwrite)
    /// an appearance override on the occurrence under the playhead.
    func changeProgrammeAspect(_ ratio: CanvasAspectRatio, custom: CanvasCustomAspectRatio? = nil) throws {
        var canvas = project.canvas
        canvas.aspectRatio = ratio
        if let custom { canvas.customAspectRatio = custom }
        guard let command = ProjectCommand.replacingCanvas(in: project, with: canvas) else { return }
        try perform(command, actionName: "调整画布比例")
    }

    func replaceCanvas(with style: CanvasStyle, actionName: String? = nil) throws {
        if let id = sceneEditingSegmentID, project.timeline.recordingSegment(id: id) != nil {
            var presented = sceneEditingProject
            presented.canvas = style
            try replaceProject(with: Self.storingSceneEdit(presented, in: project, segmentID: id), actionName: actionName)
            return
        }
        guard let command = ProjectCommand.replacingCanvas(in: project, with: style) else { return }
        try perform(command, actionName: actionName)
    }

    func replaceCamera(with style: CameraStyle, actionName: String? = nil) throws {
        if let id = sceneEditingSegmentID, project.timeline.recordingSegment(id: id) != nil {
            var presented = sceneEditingProject
            presented.camera = style
            try replaceProject(with: Self.storingSceneEdit(presented, in: project, segmentID: id), actionName: actionName)
            return
        }
        guard let command = ProjectCommand.replacingCamera(in: project, with: style) else { return }
        try perform(command, actionName: actionName)
    }

    func replaceAudio(with style: AudioStyle, actionName: String? = nil) throws {
        guard let command = ProjectCommand.replacingAudio(in: project, with: style) else { return }
        try perform(command, actionName: actionName)
    }

    func replaceCursor(with style: CursorStyle, actionName: String? = nil) throws {
        if let id = sceneEditingSegmentID, project.timeline.recordingSegment(id: id) != nil {
            var presented = sceneEditingProject
            presented.cursorStyle = style
            try replaceProject(with: Self.storingSceneEdit(presented, in: project, segmentID: id), actionName: actionName)
            return
        }
        guard let command = ProjectCommand.replacingCursor(in: project, with: style) else { return }
        try perform(command, actionName: actionName)
    }

    func replaceMotion(with style: MotionStyle, actionName: String? = nil) throws {
        if let id = sceneEditingSegmentID, project.timeline.recordingSegment(id: id) != nil {
            var presented = sceneEditingProject
            presented.motion = style
            try replaceProject(with: Self.storingSceneEdit(presented, in: project, segmentID: id), actionName: actionName)
            return
        }
        guard let command = ProjectCommand.replacingMotion(in: project, with: style) else { return }
        try perform(command, actionName: actionName)
    }

    func replaceExportSettings(
        with settings: ExportSettings,
        actionName: String? = nil
    ) throws {
        guard let command = ProjectCommand.replacingExportSettings(
            in: project,
            with: settings
        ) else { return }
        // Export choices are persisted with the project, but they are not an
        // edit to the video itself. Keeping them out of the document undo
        // stack means Cmd-Z still targets the user's last visible edit after
        // the export sheet closes.
        try apply(
            command,
            actionName: actionName ?? "调整导出设置",
            registersUndo: false
        )
    }

    func splitPrimarySegment(
        atOutputTime outputTime: TimeInterval,
        sourceDurations: [UUID: TimeInterval],
        newRightSegmentID: UUID = UUID(),
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.splitPrimarySegment(
            in: project.timeline,
            atOutputTime: outputTime,
            newRightSegmentID: newRightSegmentID,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "拆分主片段")
    }

    func setPrimarySegmentPlaybackRate(
        id: UUID,
        rate: Double,
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.settingPlaybackRate(
            rate,
            for: id,
            in: project.timeline,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "调整片段速度")
    }

    @discardableResult
    func addMosaic(
        at time: TimeInterval,
        outputDuration: TimeInterval,
        style: MosaicEffectStyle = .blur,
        actionName: String = "添加柔化"
    ) throws -> UUID {
        let safeStart = min(
            max(time, 0),
            max(outputDuration - min(0.25, max(outputDuration, 0)), 0)
        )
        let clip = MosaicClip(
            timing: OverlayTiming(
                startTime: safeStart,
                duration: max(
                    min(3, outputDuration - safeStart),
                    min(0.25, max(outputDuration, 0))
                )
            ),
            style: style
        )
        var timeline = project.timeline
        timeline.mosaicClips.append(clip)
        try replaceTimeline(with: timeline, actionName: actionName)
        selection = .mosaic(clip.id)
        return clip.id
    }

    static func stickerPosition(in timeline: ProjectTimeline, at safeStart: TimeInterval) -> NormalizedPoint {
        let activeStickers = timeline.stickerClips.filter {
            $0.timing.contains(safeStart)
        }
        let candidatePositions = [
            NormalizedPoint(x: 0.5, y: 0.5),
            NormalizedPoint(x: 0.20, y: 0.22),
            NormalizedPoint(x: 0.80, y: 0.22),
            NormalizedPoint(x: 0.20, y: 0.78),
            NormalizedPoint(x: 0.80, y: 0.78),
            NormalizedPoint(x: 0.5, y: 0.20),
            NormalizedPoint(x: 0.5, y: 0.80),
            NormalizedPoint(x: 0.18, y: 0.5),
            NormalizedPoint(x: 0.82, y: 0.5),
        ]
        return candidatePositions.max { lhs, rhs in
            func clearance(_ candidate: NormalizedPoint) -> Double {
                guard !activeStickers.isEmpty else {
                    return candidate == candidatePositions[0] ? 1 : 0
                }
                return activeStickers.map {
                    hypot(
                        candidate.x - $0.position.x,
                        candidate.y - $0.position.y
                    )
                }.min() ?? 0
            }
            return clearance(lhs) < clearance(rhs)
        } ?? candidatePositions[0]
    }

    @discardableResult
    func addSticker(
        relativePath: String,
        assetName: String? = nil,
        preferredDuration: TimeInterval? = nil,
        at time: TimeInterval,
        outputDuration: TimeInterval,
        actionName: String = "添加贴图"
    ) throws -> UUID {
        let safeStart = min(
            max(time, 0),
            max(outputDuration - min(0.25, max(outputDuration, 0)), 0)
        )
        let hasStickers = project.timeline.stickerClips.contains { $0.timing.contains(safeStart) }
        let position = Self.stickerPosition(in: project.timeline, at: safeStart)
        var clip = StickerClip(
            timing: OverlayTiming(
                startTime: safeStart,
                duration: max(
                    min(
                        preferredDuration ?? 3,
                        outputDuration - safeStart
                    ),
                    min(0.25, max(outputDuration, 0))
                )
            ),
            relativePath: relativePath,
            position: position,
            width: hasStickers ? 0.28 : 0.38,
            layerIndex: 0
        )
        clip.layerIndex = project.timeline.visualLayer(for: clip.timing)
        AppPreferences.applyRememberedStickerCreationDefaults(to: &clip)
        var timeline = project.timeline
        timeline.stickerClips.append(clip)
        // The bin and the placed clip share one portable project file and
        // one undo step. Reusing a picture must not create another bin tile.
        let path = ProjectFiles.portable(ProjectFiles.resolve(relativePath))
        if !timeline.mediaAssets.contains(where: {
            $0.kind == .image && ProjectFiles.portable(ProjectFiles.resolve($0.path)) == path
        }) {
            timeline.mediaAssets.append(MediaAsset(path: path, kind: .image,
                name: assetName ?? URL(fileURLWithPath: relativePath).lastPathComponent))
        }
        try replaceTimeline(with: timeline, actionName: actionName)
        selection = .sticker(clip.id)
        return clip.id
    }

    /// HTML pages author their composition in the project canvas coordinate space.
    func addAnimation(
        sourcePath: String,
        at time: TimeInterval,
        outputDuration: TimeInterval,
        sourceRange: ClosedRange<TimeInterval>? = nil,
        requestedDuration: TimeInterval? = nil,
        position: NormalizedPoint = .init(x: 0.5, y: 0.5),
        width: Double? = nil,
        sound: URL? = nil,
        actionName: String = "添加动效"
    ) throws -> UUID {
        let safeStart = Self.animationStart(time, outputDuration: outputDuration)
        let isHTML = HTMLMotion.isHTMLMotion(sourcePath)
        let declared = isHTML ? HTMLMotion.declaredDuration(path: ProjectFiles.resolve(sourcePath)) : nil
        let wanted = sourceRange.map { max($0.upperBound - $0.lowerBound, 0.05) } ?? requestedDuration ?? declared ?? 3
        let timing = OverlayTiming(
            startTime: safeStart,
            duration: min(wanted, outputDuration - safeStart)
        )
        let clip = try Self.makeAnimationClip(path: sourcePath, timing: timing,
            layer: project.timeline.visualLayer(for: timing), sourceStart: sourceRange?.lowerBound ?? 0,
            position: position, width: width ?? (isHTML ? 1 : 0.5), sound: sound)
        var timeline = project.timeline
        timeline.animationClips.append(clip)
        try replaceTimeline(with: timeline, actionName: actionName)
        selection = .animation(clip.id)
        return clip.id
    }

    static func makeAnimationClip(path: String, timing: OverlayTiming, layer: Int, sourceStart: TimeInterval,
                                  position: NormalizedPoint = .init(x: 0.5, y: 0.5),
                                  width: Double = 1, sound: URL? = nil) throws -> AnimationClip {
        var clip = AnimationClip(timing: timing, sourcePath: path, position: position, width: width, layerIndex: layer)
        clip.soundtrack = try HTMLMotion.placementSound(at: path, override: sound)
        clip.cameraSlot = HTMLMotion.cameraSlot(at: path)
        clip.timeOffset = max(sourceStart, 0)
        return clip
    }

    static func animationStart(_ time: TimeInterval, outputDuration: TimeInterval) -> TimeInterval {
        min(max(time, 0), max(outputDuration - 0.05, 0))
    }

    func removeSelectedOverlay(actionName: String = "删除叠加内容") throws {
        guard let target = EditorTimelineDeleteTarget(selection: selection) else { return }
        try removeOverlay(target, actionName: actionName)
    }

    /// A deferred keyboard command or context menu owns the ID it was invoked on.
    func removeOverlay(_ target: EditorTimelineDeleteTarget, actionName: String = "删除叠加内容") throws {
        var timeline = project.timeline
        switch target {
        case let .screenEffect(id):
            timeline.screenEffectClips.removeAll { $0.id == id }
        case let .mosaic(id):
            timeline.mosaicClips.removeAll { $0.id == id }
        case let .sticker(id):
            timeline.stickerClips.removeAll { $0.id == id }
        case let .animation(id):
            timeline.animationClips.removeAll { $0.id == id }
        case let .audioClip(id):
            timeline.audioClips.removeAll { $0.id == id }
        case let .subtitle(id):
            timeline.subtitleCues.removeAll { $0.id == id }
        case let .videoClip(id):
            timeline.videoClips.removeAll { $0.id == id }
        default:
            return
        }
        if timeline != project.timeline {
            try replaceTimeline(with: timeline, actionName: actionName)
        }
        // A second deferred delete may find the clip already gone. Clear
        // only that stale selection, without making another undo entry.
        if EditorTimelineDeleteTarget(selection: selection) == target { selection = .canvas }
    }

    func trimPrimarySegment(
        id: UUID,
        edge: RecordingSegmentTrimEdge,
        toOutputTime outputTime: TimeInterval,
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.trimPrimarySegment(
            in: project.timeline,
            segmentID: id,
            edge: edge,
            toOutputTime: outputTime,
            sourceDurations: sourceDurations,
            defaultTransitionDuration: project.motion.defaultZoomTransitionDuration
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "裁切主片段")
    }

    func removePrimarySegment(
        id: UUID,
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.removePrimarySegment(
            from: project.timeline,
            segmentID: id,
            sourceDurations: sourceDurations,
            defaultTransitionDuration: project.motion.defaultZoomTransitionDuration
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "删除主片段")
    }

    func movePrimarySegment(
        id: UUID,
        toIndex: Int,
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.movePrimarySegment(
            in: project.timeline,
            segmentID: id,
            toIndex: toIndex,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "调整主片段顺序")
    }

    func restorePrimaryGap(
        previousSegmentID: UUID,
        nextSegmentID: UUID,
        restoredSegmentID: UUID = UUID(),
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.restorePrimaryGap(
            in: project.timeline,
            previousSegmentID: previousSegmentID,
            nextSegmentID: nextSegmentID,
            restoredSegmentID: restoredSegmentID,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "还原该处剪切")
    }

    func restorePrimaryLeadingGap(
        restoredSegmentID: UUID = UUID(),
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.restorePrimaryLeadingGap(
            in: project.timeline,
            restoredSegmentID: restoredSegmentID,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "还原开头剪切")
    }

    func restorePrimaryTrailingGap(
        restoredSegmentID: UUID = UUID(),
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.restorePrimaryTrailingGap(
            in: project.timeline,
            restoredSegmentID: restoredSegmentID,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "还原结尾剪切")
    }

    func mergeAdjacentPrimarySegments(
        previousSegmentID: UUID,
        nextSegmentID: UUID,
        sourceDurations: [UUID: TimeInterval],
        actionName: String? = nil
    ) throws {
        let timeline = try ProjectTimelineEditing.mergeAdjacentPrimarySegments(
            in: project.timeline,
            previousSegmentID: previousSegmentID,
            nextSegmentID: nextSegmentID,
            sourceDurations: sourceDurations
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "合并相邻主片段")
    }

    func insertScreenMotion(_ clip: ScreenMotionClip, actionName: String? = nil) throws {
        var clip = clip
        if !Self.isAgentMutation, clip.lensOverride == nil { clip.lensOverride = lensForNewShot }
        let timeline = try ProjectTimelineEditing.insertingScreenMotion(clip, in: project.timeline)
        try replaceTimeline(with: timeline, actionName: actionName ?? "添加屏幕 3D")
    }

    func removeScreenMotion(id: UUID, actionName: String? = nil) throws {
        let timeline = try ProjectTimelineEditing.removingScreenMotion(
            id: id,
            from: project.timeline,
            defaultReturn: project.motion.defaultZoomTransitionDuration
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "删除屏幕 3D")
    }

    func insertCameraMotion(_ clip: CameraMotionClip, actionName: String? = nil) throws {
        let timeline = try ProjectTimelineEditing.insertingCameraMotion(clip, in: project.timeline)
        try replaceTimeline(with: timeline, actionName: actionName ?? "添加摄像运动")
    }

    func removeCameraMotion(id: UUID, actionName: String? = nil) throws {
        let timeline = try ProjectTimelineEditing.removingCameraMotion(
            id: id,
            from: project.timeline,
            defaultReturn: project.motion.defaultZoomTransitionDuration
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "删除摄像运动")
    }

    func replaceCameraMotion(_ clip: CameraMotionClip, actionName: String? = nil) throws {
        let timeline = try ProjectTimelineEditing.replacingCameraMotion(
            id: clip.id,
            in: project.timeline,
            with: clip
        )
        try replaceTimeline(with: timeline, actionName: actionName ?? "调整摄像运动")
    }

    func replaceProject(with replacement: RecorderProject, actionName: String? = nil) throws {
        guard let command = ProjectCommand.replacingProject(project, with: replacement) else { return }
        try perform(command, actionName: actionName)
    }

    func insertZoom(_ clip: ZoomAnimationClip, actionName: String? = nil) throws {
        var clip = clip
        if !Self.isAgentMutation, clip.target == .recording, clip.lensOverride == nil {
            clip.lensOverride = lensForNewShot
        }
        try perform(ProjectCommand.insertingZoom(clip, in: project), actionName: actionName)
    }

    func removeZoom(id: UUID, actionName: String? = nil) throws {
        try perform(ProjectCommand.removingZoom(id: id, from: project), actionName: actionName)
    }

    func replaceZoom(_ clip: ZoomAnimationClip, actionName: String? = nil) throws {
        guard let command = try ProjectCommand.replacingZoom(id: clip.id, in: project, with: clip) else { return }
        try perform(command, actionName: actionName)
    }
}
