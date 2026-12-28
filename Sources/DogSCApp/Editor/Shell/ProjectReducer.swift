import Foundation
import RecorderCore

// MARK: - Reversible project commands

enum ProjectCommand: Equatable, Sendable {
    case replaceCanvas(before: CanvasStyle, after: CanvasStyle)
    case replaceCamera(before: CameraStyle, after: CameraStyle)
    case replaceAudio(before: AudioStyle, after: AudioStyle)
    case replaceCursor(before: CursorStyle, after: CursorStyle)
    case replaceMotion(before: MotionStyle, after: MotionStyle)
    case replaceExportSettings(before: ExportSettings, after: ExportSettings)
    case replaceTimeline(before: ProjectTimeline, after: ProjectTimeline)
    case replaceProject(before: RecorderProject, after: RecorderProject)
    case insertZoom(ZoomAnimationClip)
    case removeZoom(ZoomAnimationClip)
    case replaceZoom(before: ZoomAnimationClip, after: ZoomAnimationClip)
    indirect case batch([ProjectCommand])

    var inverse: ProjectCommand {
        switch self {
        case let .replaceCanvas(before, after):
            return .replaceCanvas(before: after, after: before)
        case let .replaceCamera(before, after):
            return .replaceCamera(before: after, after: before)
        case let .replaceAudio(before, after):
            return .replaceAudio(before: after, after: before)
        case let .replaceCursor(before, after):
            return .replaceCursor(before: after, after: before)
        case let .replaceMotion(before, after):
            return .replaceMotion(before: after, after: before)
        case let .replaceExportSettings(before, after):
            return .replaceExportSettings(before: after, after: before)
        case let .replaceTimeline(before, after):
            return .replaceTimeline(before: after, after: before)
        case let .replaceProject(before, after):
            return .replaceProject(before: after, after: before)
        case let .insertZoom(clip):
            return .removeZoom(clip)
        case let .removeZoom(clip):
            return .insertZoom(clip)
        case let .replaceZoom(before, after):
            return .replaceZoom(before: after, after: before)
        case let .batch(commands):
            return .batch(commands.reversed().map(\.inverse))
        }
    }

    var defaultActionName: String {
        switch self {
        case .replaceCanvas:
            return "调整画布"
        case .replaceCamera:
            return "调整摄像头"
        case .replaceAudio:
            return "调整音频"
        case .replaceCursor:
            return "调整光标"
        case .replaceMotion:
            return "调整动画手感"
        case .replaceExportSettings:
            return "调整导出设置"
        case .replaceTimeline:
            return "调整时间线"
        case .replaceProject:
            return "调整项目"
        case .insertZoom:
            return "添加缩放"
        case .removeZoom:
            return "删除缩放"
        case .replaceZoom:
            return "调整缩放"
        case .batch:
            return "批量调整"
        }
    }

    static func replacingCanvas(in project: RecorderProject, with style: CanvasStyle) -> ProjectCommand? {
        guard project.canvas != style else { return nil }
        return .replaceCanvas(before: project.canvas, after: style)
    }

    static func replacingCamera(in project: RecorderProject, with style: CameraStyle) -> ProjectCommand? {
        guard project.camera != style else { return nil }
        return .replaceCamera(before: project.camera, after: style)
    }

    static func replacingAudio(in project: RecorderProject, with style: AudioStyle) -> ProjectCommand? {
        guard project.audio != style else { return nil }
        return .replaceAudio(before: project.audio, after: style)
    }

    static func replacingCursor(in project: RecorderProject, with style: CursorStyle) -> ProjectCommand? {
        guard project.cursorStyle != style else { return nil }
        return .replaceCursor(before: project.cursorStyle, after: style)
    }

    static func replacingMotion(in project: RecorderProject, with style: MotionStyle) -> ProjectCommand? {
        guard project.motion != style else { return nil }
        return .replaceMotion(before: project.motion, after: style)
    }

    static func replacingExportSettings(
        in project: RecorderProject,
        with settings: ExportSettings
    ) -> ProjectCommand? {
        guard project.exportSettings != settings else { return nil }
        return .replaceExportSettings(before: project.exportSettings, after: settings)
    }

    static func replacingTimeline(
        in project: RecorderProject,
        with timeline: ProjectTimeline
    ) -> ProjectCommand? {
        guard project.timeline != timeline else { return nil }
        return .replaceTimeline(before: project.timeline, after: timeline)
    }

    static func replacingProject(
        _ project: RecorderProject,
        with replacement: RecorderProject
    ) -> ProjectCommand? {
        guard project != replacement else { return nil }
        return .replaceProject(before: project, after: replacement)
    }

    /// Builds one atomic command from independently optional domain changes.
    /// Callers can therefore prepare every affected domain from the same
    /// baseline without manufacturing no-op commands. A single real change is
    /// returned directly; multiple changes preserve their authored order.
    static func batching(_ optionalCommands: [ProjectCommand?]) -> ProjectCommand? {
        let commands = optionalCommands.compactMap { $0 }.flatMap(flattenedCommands)
        switch commands.count {
        case 0:
            return nil
        case 1:
            return commands[0]
        default:
            return .batch(commands)
        }
    }

    private static func flattenedCommands(_ command: ProjectCommand) -> [ProjectCommand] {
        guard case let .batch(commands) = command else { return [command] }
        return commands.flatMap(flattenedCommands)
    }

    static func insertingZoom(_ clip: ZoomAnimationClip, in project: RecorderProject) throws -> ProjectCommand {
        guard !project.zoomAnimations.contains(where: { $0.id == clip.id }) else {
            throw ProjectCommandError.duplicateZoomID(clip.id)
        }
        return .insertZoom(clip)
    }

    static func removingZoom(id: UUID, from project: RecorderProject) throws -> ProjectCommand {
        guard let removed = project.zoomAnimations.first(where: { $0.id == id }) else {
            throw ProjectCommandError.missingZoom(id)
        }
        var timeline = project.timeline
        timeline.removeZoomClips([id], defaultReturn: project.motion.defaultZoomTransitionDuration)
        return replacingTimeline(in: project, with: timeline) ?? .removeZoom(removed)
    }

    static func replacingZoom(
        id: UUID,
        in project: RecorderProject,
        with clip: ZoomAnimationClip
    ) throws -> ProjectCommand? {
        guard id == clip.id else {
            throw ProjectCommandError.mismatchedZoomID(expected: id, actual: clip.id)
        }
        guard let existing = project.zoomAnimations.first(where: { $0.id == id }) else {
            throw ProjectCommandError.missingZoom(id)
        }
        guard existing != clip else { return nil }
        var moved = clip
        if moved.target == .recording {
            moved.lensOverride = project.carriedLens(from: existing.startTime, to: clip.startTime,
                override: clip.lensOverride, texture: clip.textureOverride)
        }
        return .replaceZoom(before: existing, after: moved)
    }

    /// Converts a transient gesture into one domain-specific command. Changes
    /// outside the selected domain are intentionally ignored.
    static func committing(_ draft: EditorInteractionDraft) throws -> ProjectCommand? {
        let before = draft.baselineProject
        let after = draft.previewProject
        if draft.sceneSegmentID != nil { return replacingProject(before, with: after) }

        switch draft.commandScope {
        case .project:
            return replacingProject(before, with: after)
        case .canvas:
            return replacingCanvas(in: before, with: after.canvas)
        case .camera:
            return replacingCamera(in: before, with: after.camera)
        case .audio:
            return replacingAudio(in: before, with: after.audio)
        case .cursor:
            return replacingCursor(in: before, with: after.cursorStyle)
        case .motion:
            return replacingMotion(in: before, with: after.motion)
        case .motionTiming:
            var timeline = before.timeline
            timeline.screenMotionClips = after.timeline.screenMotionClips
            timeline.cameraMotionClips = after.timeline.cameraMotionClips
            return replacingTimeline(in: before, with: timeline)
        case .selection:
            break
        }

        switch draft.selection {
        case .canvas, .screen, .crop:
            return replacingCanvas(in: before, with: after.canvas)
        case .camera:
            return replacingCamera(in: before, with: after.camera)
        case .audio:
            return replacingAudio(in: before, with: after.audio)
        case .cursor:
            return replacingCursor(in: before, with: after.cursorStyle)
        case .zoomTrack, .screenMotionTrack:
            return nil
        case .keyboard, .primarySegment, .screenEffect, .mosaic, .sticker, .animation, .audioClip, .subtitle, .videoClip:
            return replacingTimeline(in: before, with: after.timeline)
        case .zoom:
            // 缩放手势可能同时改动相邻片段（相接修复/回落时长归一），按整段
            // 数组比对并作为一次时间线替换提交，撤销才能精确还原全部改动。
            guard before.zoomAnimations != after.zoomAnimations else { return nil }
            var timeline = before.timeline
            timeline.zoomClips = after.zoomAnimations
            timeline.shotCreationLens = after.timeline.shotCreationLens
            return replacingTimeline(in: before, with: timeline)
        case let .screenMotion(id):
            guard let edited = after.timeline.screenMotionClips.first(where: { $0.id == id }) else {
                throw ProjectCommandError.invalidTimeline(reason: "屏幕 3D 草稿不完整。")
            }
            var isolatedTimeline = try ProjectTimelineEditing.replacingScreenMotion(
                id: id,
                in: before.timeline,
                with: edited
            )
            isolatedTimeline.shotCreationLens = after.timeline.shotCreationLens
            return replacingTimeline(in: before, with: isolatedTimeline)
        case let .cameraMotion(id):
            guard let edited = after.timeline.cameraMotionClips.first(where: { $0.id == id }) else {
                throw ProjectCommandError.invalidTimeline(reason: "摄像运动草稿不完整。")
            }
            let isolatedTimeline = try ProjectTimelineEditing.replacingCameraMotion(
                id: id,
                in: before.timeline,
                with: edited
            )
            return replacingTimeline(in: before, with: isolatedTimeline)
        }
    }
}

enum ProjectCommandError: Error, Equatable, LocalizedError, Sendable {
    case staleState(domain: String)
    case duplicateZoomID(UUID)
    case missingZoom(UUID)
    case mismatchedZoomID(expected: UUID, actual: UUID)
    case invalidZoom(UUID, reason: String)
    case overlappingZoom(UUID, UUID)
    case invalidTimeline(reason: String)
    case invalidProjectDomain(String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .staleState(domain):
            return String(format: appLocalized("无法应用命令：%@ 已被其他编辑修改。"), appLocalized(domain))
        case .duplicateZoomID:
            return appLocalized("无法添加缩放：轨道中已存在相同片段。")
        case .missingZoom:
            return appLocalized("无法修改缩放：片段已不存在，请重新选择后再试。")
        case .mismatchedZoomID:
            return appLocalized("无法替换缩放：片段已发生变化，请重新选择后再试。")
        case let .invalidZoom(_, reason):
            return String(format: appLocalized("缩放片段无效：%@"), appLocalized(reason))
        case .overlappingZoom:
            return appLocalized("缩放片段的生效区间发生重叠。")
        case let .invalidTimeline(reason):
            return String(format: appLocalized("时间线无效：%@"), appLocalized(reason))
        case let .invalidProjectDomain(domain, reason):
            return String(format: appLocalized("%@参数无效：%@"), appLocalized(domain), appLocalized(reason))
        }
    }
}

enum ProjectReducer {
    static func apply(_ command: ProjectCommand, to project: inout RecorderProject) throws {
        switch command {
        case let .replaceCanvas(before, after):
            guard project.canvas == before else {
                throw ProjectCommandError.staleState(domain: "画布")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.canvas = after

        case let .replaceCamera(before, after):
            guard project.camera == before else {
                throw ProjectCommandError.staleState(domain: "摄像头")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.camera = after

        case let .replaceAudio(before, after):
            guard project.audio == before else {
                throw ProjectCommandError.staleState(domain: "音频")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.audio = after

        case let .replaceCursor(before, after):
            guard project.cursorStyle == before else {
                throw ProjectCommandError.staleState(domain: "光标")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.cursorStyle = after

        case let .replaceMotion(before, after):
            guard project.motion == before else {
                throw ProjectCommandError.staleState(domain: "动画手感")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.motion = after

        case let .replaceExportSettings(before, after):
            guard project.exportSettings == before else {
                throw ProjectCommandError.staleState(domain: "导出设置")
            }
            project.exportSettings = after

        case let .replaceTimeline(before, after):
            guard project.timeline == before else {
                throw ProjectCommandError.staleState(domain: "时间线")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project.timeline = after

        case let .replaceProject(before, after):
            guard project == before else {
                throw ProjectCommandError.staleState(domain: "项目")
            }
            try validateDomain { try ProjectValidator.validate(after) }
            project = after

        case let .insertZoom(clip):
            try validateDomain { try ProjectValidator.validate(clip) }
            guard !project.zoomAnimations.contains(where: { $0.id == clip.id }) else {
                throw ProjectCommandError.duplicateZoomID(clip.id)
            }
            var candidateTimeline = project.timeline
            candidateTimeline.zoomClips.append(clip)
            try validateDomain { try ProjectValidator.validate(candidateTimeline) }
            project.zoomAnimations.append(clip)
            sortZooms(in: &project)

        case let .removeZoom(clip):
            guard let index = project.zoomAnimations.firstIndex(where: { $0.id == clip.id }) else {
                throw ProjectCommandError.missingZoom(clip.id)
            }
            guard project.zoomAnimations[index] == clip else {
                throw ProjectCommandError.staleState(domain: "缩放片段")
            }
            var candidateTimeline = project.timeline
            candidateTimeline.zoomClips.remove(at: index)
            try validateDomain { try ProjectValidator.validate(candidateTimeline) }
            project.timeline = candidateTimeline

        case let .replaceZoom(before, after):
            guard before.id == after.id else {
                throw ProjectCommandError.mismatchedZoomID(expected: before.id, actual: after.id)
            }
            try validateDomain { try ProjectValidator.validate(after) }
            guard let index = project.zoomAnimations.firstIndex(where: { $0.id == before.id }) else {
                throw ProjectCommandError.missingZoom(before.id)
            }
            guard project.zoomAnimations[index] == before else {
                throw ProjectCommandError.staleState(domain: "缩放片段")
            }
            var candidateTimeline = project.timeline
            candidateTimeline.zoomClips[index] = after
            try validateDomain { try ProjectValidator.validate(candidateTimeline) }
            project.zoomAnimations[index] = after
            sortZooms(in: &project)

        case let .batch(commands):
            var candidate = project
            for command in commands {
                try apply(command, to: &candidate)
            }
            try validateDomain { try ProjectValidator.validate(candidate) }
            project = candidate
        }
    }

    private static func sortZooms(in project: inout RecorderProject) {
        project.zoomAnimations.sort { lhs, rhs in
            if lhs.startTime != rhs.startTime {
                return lhs.startTime < rhs.startTime
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func validateDomain(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch let error as ProjectValidationError {
            throw commandError(for: error)
        }
    }

    private static func commandError(
        for error: ProjectValidationError
    ) -> ProjectCommandError {
        switch error {
        case let .invalidCanvas(reason):
            return .invalidProjectDomain("画布", reason: reason)
        case let .invalidCamera(reason):
            return .invalidProjectDomain("摄像头", reason: reason)
        case let .invalidAudio(reason):
            return .invalidProjectDomain("音频", reason: reason)
        case let .invalidCursor(reason):
            return .invalidProjectDomain("光标", reason: reason)
        case let .invalidMotion(reason):
            return .invalidProjectDomain("动画", reason: reason)
        case let .invalidOpening(reason):
            return .invalidProjectDomain("开场编排", reason: reason)
        case let .invalidZoom(id, reason):
            return .invalidZoom(id, reason: reason)
        case let .duplicateZoomID(id):
            return .duplicateZoomID(id)
        case let .overlappingZoom(id, otherID):
            return .overlappingZoom(id, otherID)
        case let .invalidTimeline(reason):
            return .invalidTimeline(reason: reason)
        }
    }

}


extension ProjectTimeline {
    /// Repair the exit only on surviving predecessors of a removed run.
    /// Use the authored duration, including an explicit zero, and fit the new gap.
    mutating func removeZoomClips(_ ids: Set<UUID>, defaultReturn: TimeInterval) {
        guard !ids.isEmpty else { return }
        let ordered = zoomClips.sorted {
            $0.startTime == $1.startTime ? $0.id.uuidString < $1.id.uuidString : $0.startTime < $1.startTime
        }
        var predecessors = Set<UUID>()
        for (left, right) in zip(ordered, ordered.dropFirst()) where ids.contains(right.id) {
            predecessors.insert(left.id)
        }
        var remaining = ordered.filter { !ids.contains($0.id) }
        for index in remaining.indices where predecessors.contains(remaining[index].id) {
            var clip = remaining[index]
            let gap = index + 1 < remaining.count ? remaining[index + 1].startTime - clip.endTime : .infinity
            guard gap > ZoomInterpolator.adjacencyTolerance else { continue }
            let requested = clip.requestedExitDuration(defaultTransition: defaultReturn)
            let fitted = min(requested, gap)
            guard abs(fitted - clip.exitDuration) > 0.000_001 else { continue }
            clip.preserveTransitionIntent(defaultTransition: defaultReturn)
            if fitted > clip.exitDuration { clip.exitProgressOffset = 0 }
            clip.exitDuration = fitted
            remaining[index] = clip
        }
        zoomClips = remaining
    }

    mutating func removeMotionClips(zooms: Set<UUID>, screens: Set<UUID>, cameras: Set<UUID>,
                                    defaultReturn: TimeInterval) throws {
        removeZoomClips(zooms, defaultReturn: defaultReturn)
        for id in screens {
            self = try ProjectTimelineEditing.removingScreenMotion(id: id, from: self, defaultReturn: defaultReturn)
        }
        for id in cameras {
            self = try ProjectTimelineEditing.removingCameraMotion(id: id, from: self, defaultReturn: defaultReturn)
        }
    }
}
