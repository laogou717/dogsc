import AppKit
import Foundation
import RecorderCore
import SwiftUI

extension EditorInspectorView {
    func addScreenMotionAtPlayhead() {
        let clips = editorStore.project.timeline.screenMotionClips
        if let active = clips.first(where: {
            playbackTime >= $0.timing.startTime && playbackTime < $0.timing.endTime
        }) {
            visibleTimelineTracks.insert(.screenMotion)
            editorStore.selection = .screenMotion(active.id)
            return
        }
        let style = editorStore.sceneEditingProject.motion.defaultScreenMotion
            ?? AppPreferences.rememberedScreenMotionCreationStyle
        guard let timing = EditorTimelineMath.fitMotionTiming(
            start: playbackTime,
            end: playbackTime,
            among: clips.map(\.timing),
            duration: timelineDuration,
            easing: style?.easing ?? editorStore.sceneEditingProject.motion.defaultZoomEasing,
            returnDuration: style?.returnDuration ?? editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration,
            leadInDuration: style?.leadInDuration ?? editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration
        ) else {
            onError("播放头附近没有空间添加屏幕 3D，请先移动播放头。")
            return
        }
        let clip = MotionInspectorLogic.screenClip(timing: timing, style: style, canvas: editorStore.sceneEditingProject.canvas)
        performEditorCommand {
            try editorStore.insertScreenMotion(clip, actionName: "在播放头添加屏幕 3D")
            visibleTimelineTracks.insert(.screenMotion)
            editorStore.selection = .screenMotion(clip.id)
        }
    }

    func addCameraMotionAtPlayhead() {
        let clips = editorStore.project.timeline.cameraMotionClips
        if let active = clips.first(where: {
            playbackTime >= $0.timing.startTime && playbackTime < $0.timing.endTime
        }) {
            visibleTimelineTracks.insert(.cameraMotion)
            editorStore.selection = .cameraMotion(active.id)
            return
        }
        guard let timing = EditorTimelineMath.fitMotionTiming(
            start: playbackTime,
            end: playbackTime,
            among: clips.map(\.timing),
            duration: timelineDuration,
            easing: editorStore.sceneEditingProject.motion.defaultZoomEasing,
            returnDuration: editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration,
            leadInDuration: editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration
        ) else {
            onError("播放头附近没有空间添加摄像运动，请先移动播放头。")
            return
        }
        let clip = CameraMotionClip(
            timing: timing,
            target: MotionInspectorLogic.cameraTarget(at: timing.startTime, in: editorStore.project)
        )
        performEditorCommand {
            try editorStore.insertCameraMotion(clip, actionName: "在播放头添加摄像运动")
            visibleTimelineTracks.insert(.cameraMotion)
            editorStore.selection = .cameraMotion(clip.id)
        }
    }

    /// 布局预设按钮：在播放头处以一次缓动过渡（≈淡入淡出）切到指定布局；
    /// 播放头已落在某段布局动画内时改为直接更新该段的目标。
    func cameraLayoutPresetButton(
        _ title: String,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        EditorCameraLayoutPresetButton(title: title, icon: icon, action: action)
    }

    /// 插入（或更新播放头所在的）布局动画。`screenTarget` 非空时同时插入/更新
    /// 同时间窗的屏幕动画并配对 groupID（拖动一侧另一侧跟随），两条轨道一次
    /// replaceTimeline 提交，撤销也是一次。
    func insertCameraLayoutPreset(
        layout: CameraLayoutMode,
        position: NormalizedPoint,
        size: Double,
        roundness: Double? = nil,
        screenTarget: ScreenMotionState? = nil
    ) {
        var timeline = editorStore.project.timeline
        let cameraTarget = CameraMotionState(
            layout: layout,
            position: position,
            size: size,
            roundness: roundness ?? editorStore.sceneEditingProject.camera.roundness,
            opacity: 1
        )

        // 配对 ID：两侧已有配对则沿用，否则新建
        let activeCamera = timeline.cameraMotionClips.first(where: {
            playbackTime >= $0.timing.startTime && playbackTime < $0.timing.endTime
        })
        let activeScreen = screenTarget == nil ? nil : timeline.screenMotionClips.first(where: {
            playbackTime >= $0.timing.startTime && playbackTime < $0.timing.endTime
        })
        let pairID = screenTarget == nil
            ? nil
            : (activeCamera?.groupID ?? activeScreen?.groupID ?? UUID())

        let timing: TransitionTiming
        let selectedCameraClipID: UUID
        if let activeCamera {
            timing = activeCamera.timing
            selectedCameraClipID = activeCamera.id
            if let index = timeline.cameraMotionClips.firstIndex(where: { $0.id == activeCamera.id }) {
                timeline.cameraMotionClips[index].target = cameraTarget
                timeline.cameraMotionClips[index].groupID = pairID
            }
        } else {
            // 与时间线上手动点击创建完全一致：贴合相邻片段、带默认回落时长，
            // 片段结束后自动回到基础状态（布局想“变回来”不需要再手动加动画）。
            // 组合预设的两侧时间窗取两条轨道的并集贴合，保证成对一致。
            let among = timeline.cameraMotionClips.map(\.timing)
                + (screenTarget == nil ? [] : timeline.screenMotionClips.map(\.timing))
            guard let fitted = EditorTimelineMath.fitMotionTiming(
                start: playbackTime,
                end: playbackTime,
                among: among,
                duration: timelineDuration,
                easing: editorStore.sceneEditingProject.motion.defaultZoomEasing,
                returnDuration: editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration,
                leadInDuration: editorStore.sceneEditingProject.motion.defaultZoomTransitionDuration
            ) else {
                onError("播放头附近没有空间添加布局动画，请先移动播放头。")
                return
            }
            let clip = CameraMotionClip(timing: fitted, target: cameraTarget, groupID: pairID)
            timing = fitted
            selectedCameraClipID = clip.id
            timeline.cameraMotionClips.append(clip)
        }

        if let screenTarget {
            if let activeScreen,
               let index = timeline.screenMotionClips.firstIndex(where: { $0.id == activeScreen.id }) {
                timeline.screenMotionClips[index].target = screenTarget
                timeline.screenMotionClips[index].groupID = pairID
            } else {
                var shot = ScreenMotionClip(timing: timing, target: screenTarget, groupID: pairID)
                shot.lensOverride = editorStore.lensForNewShot
                timeline.screenMotionClips.append(shot)
            }
            timeline.screenMotionClips.sort { $0.timing.startTime < $1.timing.startTime }
        }
        timeline.cameraMotionClips.sort { $0.timing.startTime < $1.timing.startTime }

        performEditorCommand {
            try editorStore.replaceTimeline(with: timeline, actionName: "切换摄像头布局")
            visibleTimelineTracks.insert(.cameraMotion)
            if screenTarget != nil {
                visibleTimelineTracks.insert(.screenMotion)
            }
            editorStore.selection = .cameraMotion(selectedCameraClipID)
        }
    }

    func performEditorCommand(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            onError(error.localizedDescription)
        }
    }

    // MARK: - 自定义布局预设

    static let savedLayoutPresetsKey = "layout-presets"

    static var presetsDefaults: UserDefaults {
        UserDefaults(suiteName: "cn.laogou.dogsc") ?? .standard
    }

    static func loadSavedLayoutPresets() -> [SavedLayoutPreset] {
        guard let data = presetsDefaults.data(forKey: savedLayoutPresetsKey),
              let presets = try? JSONDecoder().decode([SavedLayoutPreset].self, from: data)
        else { return [] }
        return presets
    }

    func persistSavedLayoutPresets(_ presets: [SavedLayoutPreset]) {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        Self.presetsDefaults.set(data, forKey: Self.savedLayoutPresetsKey)
        savedLayoutPresets = presets
    }

    func saveCurrentLayoutAsPreset() {
        let name = layoutPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let camera = editorStore.sceneEditingProject.camera
        let preset = SavedLayoutPreset(
            name: name,
            layout: .shape(camera.shape),
            cameraPosition: camera.position,
            cameraSize: camera.size,
            cameraRoundness: camera.roundness,
            screenPosition: editorStore.sceneEditingProject.canvas.contentPosition,
            screenScale: editorStore.sceneEditingProject.canvas.contentScale
        )
        var presets = savedLayoutPresets.filter { $0.name != name }
        presets.append(preset)
        persistSavedLayoutPresets(presets)
    }

    func deleteSavedLayoutPreset(_ preset: SavedLayoutPreset) {
        persistSavedLayoutPresets(savedLayoutPresets.filter { $0.name != preset.name })
    }

    func applySavedLayoutPreset(_ preset: SavedLayoutPreset) {
        insertCameraLayoutPreset(
            layout: preset.layout,
            position: preset.cameraPosition,
            size: preset.cameraSize,
            roundness: preset.cameraRoundness,
            screenTarget: ScreenMotionState(
                position: preset.screenPosition,
                scale: preset.screenScale
            )
        )
    }

    var selectedZoomAnimationIndex: Int? {
        guard let selectedZoomID else { return nil }
        return editorStore.previewProject.zoomAnimations.firstIndex(where: { $0.id == selectedZoomID })
    }

    func zoomAnimationDoubleBinding(
        _ index: Int,
        keyPath: WritableKeyPath<ZoomAnimationClip, Double>
    ) -> Binding<Double> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding<Double>(
            get: {
                guard let id,
                      let currentIndex = editorStore.previewProject.zoomAnimations.firstIndex(where: { $0.id == id })
                else { return keyPath == \ZoomAnimationClip.scale ? 1.0 : 0.0 }
                return editorStore.previewProject.zoomAnimations[currentIndex][keyPath: keyPath]
            },
            set: { (value: Double) in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                var updated = current
                updated[keyPath: keyPath] = value
                updateZoomAnimation(updated)
            }
        )
    }

    func zoomAnimationFocusBinding(_ index: Int) -> Binding<NormalizedPoint> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding<NormalizedPoint>(
            get: {
                guard let id,
                      let currentIndex = editorStore.previewProject.zoomAnimations.firstIndex(where: { $0.id == id })
                else { return NormalizedPoint(x: 0.5, y: 0.5) }
                return editorStore.previewProject.zoomAnimations[currentIndex].focus
            },
            set: { value in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                var updated = current
                updated.focus = value.constrained(
                    to: ZoomViewportTransform.focusEdgeInset
                )
                updated.origin = .manual
                updateZoomAnimation(updated)
            }
        )
    }

    /// The automatic map previews the recorded pointer at the playhead. Its
    /// first edit goes through the same binding as manual focus and changes
    /// the clip's origin within that single continuous undo transaction.
    func displayedZoomFocusBinding(_ index: Int) -> Binding<NormalizedPoint> {
        let authoredFocus = zoomAnimationFocusBinding(index)
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding(
            get: {
                guard let id,
                      let clip = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id }),
                      clip.origin == .automatic, clip.target == .recording,
                      let pointer = mediaSession.mediaPlan?.pointer
                else { return authoredFocus.wrappedValue }
                let time = playbackController.outputTime
                let sampleTime = time >= clip.startTime && time < clip.endTime
                    ? time : clip.startTime
                let project = editorStore.previewProject
                var motion = project.motion
                motion.lens = project.recordingLens(for: clip)
                if motion.lens.mode != .classic {
                    let crop = project.screenCanvas(atOutputTime: sampleTime, recordingSourceID: nil).crop
                    return pointer.automaticCameraFocus(at: sampleTime, clip: clip, motion: motion, crop: crop)
                }
                return pointer.evaluation(
                    at: sampleTime,
                    motion: project.motion,
                    style: editorStore.sceneEditingPreviewProject.cursorStyle,
                    automaticEntry: clip
                ).position ?? authoredFocus.wrappedValue
            },
            set: { authoredFocus.wrappedValue = $0 }
        )
    }

    func zoomAnimationOriginBinding(_ index: Int) -> Binding<ZoomKeyframeOrigin> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding<ZoomKeyframeOrigin>(
            get: {
                guard let id,
                      let currentIndex = editorStore.previewProject.zoomAnimations.firstIndex(where: { $0.id == id })
                else { return ZoomKeyframeOrigin.manual }
                return editorStore.previewProject.zoomAnimations[currentIndex].origin
            },
            set: { (value: ZoomKeyframeOrigin) in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                var updated = current
                updated.origin = value
                updateZoomAnimation(updated)
            }
        )
    }

    func screenMotionOriginBinding(_ id: UUID) -> Binding<ZoomKeyframeOrigin> {
        Binding<ZoomKeyframeOrigin>(
            get: {
                editorStore.previewProject.timeline.screenMotionClips
                    .first(where: { $0.id == id })?.origin ?? .manual
            },
            set: { value in
                guard let index = editorStore.project.timeline.screenMotionClips.firstIndex(where: { $0.id == id }),
                      editorStore.project.timeline.screenMotionClips[index].origin != value
                else { return }
                var updated = editorStore.project
                let reference = updated.trackingReference(
                    for: updated.timeline.screenMotionClips[index], at: playbackController.outputTime,
                    pointer: mediaSession.mediaPlan?.pointer
                )
                updated.timeline.screenMotionClips[index].setPointerFollow(value == .automatic, trackingAt: reference)
                do {
                    try editorStore.replaceProject(
                        with: updated,
                        actionName: value == .automatic ? "切换屏幕 3D 为自动跟随" : "切换屏幕 3D 为手动定位"
                    )
                } catch {
                    onError(error.localizedDescription)
                }
            }
        )
    }

    func zoomAnimationTransitionDurationBinding(_ index: Int, entering: Bool) -> Binding<Double> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding(
            get: {
                guard let id,
                      let animation = editorStore.previewProject.zoomAnimations.first(where: {
                          $0.id == id
                      }) else { return 0.7 }
                return entering ? animation.requestedEnterDuration : animation.requestedExitDuration()
            },
            set: { value in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                var updated = current
                updated.preserveTransitionIntent()
                let duration = min(max(value, 0), 3)
                if entering {
                    updated.preferredEnterDuration = duration
                    updated.enterDuration = min(duration, updated.duration)
                    updated.enterProgressOffset = 0
                } else {
                    updated.preferredExitDuration = duration
                    let next = editorStore.previewProject.zoomAnimations
                        .filter { $0.id != updated.id && $0.startTime >= updated.endTime }
                        .map(\.startTime).min()
                    let gap = next.map { max($0 - updated.endTime, 0) }
                    updated.exitDuration = gap.map { $0 <= ZoomInterpolator.adjacencyTolerance ? 0 : min(duration, $0) } ?? duration
                    updated.exitProgressOffset = 0
                }
                updateZoomAnimation(updated)
            }
        )
    }

    func zoomAnimationStartBinding(_ index: Int) -> Binding<Double> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding(
            get: {
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return 0 }
                return current.startTime
            },
            set: { value in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                updateZoomTimeAnimation(
                    EditorTimelineMath.moving(
                        animation: current,
                        to: value,
                        among: editorStore.previewProject.zoomAnimations,
                        duration: timelineDuration,
                        defaultExit: editorStore.sceneEditingPreviewProject.motion.defaultZoomTransitionDuration
                    )
                )
            }
        )
    }

    func zoomAnimationDurationBinding(_ index: Int) -> Binding<Double> {
        let id = editorStore.previewProject.zoomAnimations.indices.contains(index)
            ? editorStore.previewProject.zoomAnimations[index].id
            : selectedZoomID
        return Binding(
            get: {
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return 0.16 }
                return current.duration
            },
            set: { value in
                guard let id,
                      let current = editorStore.previewProject.zoomAnimations.first(where: { $0.id == id })
                else { return }
                updateZoomTimeAnimation(
                    EditorTimelineMath.resizing(
                        animation: current,
                        proposedEnd: current.startTime + value,
                        among: editorStore.previewProject.zoomAnimations,
                        duration: timelineDuration,
                        defaultExit: editorStore.sceneEditingPreviewProject.motion.defaultZoomTransitionDuration
                    )
                )
            }
        )
    }

    func zoomTimeStepper(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        resolvedValue: @escaping (Double) -> Double
    ) -> some View {
        let step = 0.1
        let current = value.wrappedValue
        let proposedDecrease = max(current - step, range.lowerBound)
        let proposedIncrease = min(current + step, range.upperBound)
        let decreasedValue = resolvedValue(proposedDecrease)
        let increasedValue = resolvedValue(proposedIncrease)
        let format = EditorSliderValueFormat.seconds
        return EditorNumericStepControl(
            title,
            valueText: format.text(for: current),
            canDecrease: decreasedValue < current - 0.000_1,
            canIncrease: increasedValue > current + 0.000_1,
            onDecrease: {
                let proposed = max(value.wrappedValue - step, range.lowerBound)
                value.wrappedValue = resolvedValue(proposed)
            },
            onIncrease: {
                let proposed = min(value.wrappedValue + step, range.upperBound)
                value.wrappedValue = resolvedValue(proposed)
            },
            editConfiguration: EditorNumericStepEditConfiguration(
                draftText: format.editingText(for: current),
                onBegin: beginZoomTimeEditing,
                onPreview: { text in
                    guard let parsed = format.value(from: text) else {
                        updateZoomTimeTextValidity(false)
                        return false
                    }
                    updateZoomTimeTextValidity(true)
                    value.wrappedValue = resolvedValue(
                        min(max(parsed, range.lowerBound), range.upperBound)
                    )
                    return true
                },
                onCommit: commitZoomTimeEditing,
                onCancel: { _ in cancelZoomTimeEditing() }
            ),
            // Exact entry is the fast path for large changes. Keeping these two
            // buttons discrete prevents press-and-hold from producing a long
            // chain of separate document undo commands.
            repeatsSteps: false
        )
    }

    func resolvedZoomStartValue(_ index: Int, proposed: Double) -> Double {
        guard editorStore.previewProject.zoomAnimations.indices.contains(index) else {
            return proposed
        }
        let current = editorStore.previewProject.zoomAnimations[index]
        return EditorTimelineMath.moving(
            animation: current,
            to: proposed,
            among: editorStore.previewProject.zoomAnimations,
            duration: timelineDuration,
            defaultExit: editorStore.sceneEditingPreviewProject.motion.defaultZoomTransitionDuration
        ).startTime
    }

    func resolvedZoomDurationValue(_ index: Int, proposed: Double) -> Double {
        guard editorStore.previewProject.zoomAnimations.indices.contains(index) else {
            return proposed
        }
        let current = editorStore.previewProject.zoomAnimations[index]
        let resized = EditorTimelineMath.resizing(
            animation: current,
            proposedEnd: current.startTime + proposed,
            among: editorStore.previewProject.zoomAnimations,
            duration: timelineDuration,
            defaultExit: editorStore.sceneEditingPreviewProject.motion.defaultZoomTransitionDuration
        )
        return resized.duration
    }

    func beginZoomTimeEditing() {
        guard let selectedZoomID else { return }
        _ = editorStore.beginContinuousInteraction(
            commandScope: .selection,
            selection: .zoom(selectedZoomID)
        )
    }

    func updateZoomTimeTextValidity(_ isValid: Bool) {
        guard let selectedZoomID else { return }
        updateEditorTextPreviewValidity(
            store: editorStore, isValid: isValid,
            commandScope: .selection, selection: .zoom(selectedZoomID),
            actionName: "调整缩放时间"
        )
    }

    func commitZoomTimeEditing() {
        updateEditorContinuousInteraction(
            store: editorStore,
            isEditing: false,
            commandScope: .selection,
            actionName: "调整缩放时间",
            onError: onError
        )
    }

    func cancelZoomTimeEditing() {
        guard editorStore.interaction?.commandScope == .selection else { return }
        editorStore.cancelInteraction()
    }

    /// Inspector timing edits use the same draft repair as timeline dragging.
    /// In particular, breaking or creating adjacency may change the effective
    /// return window of the edited clip and its predecessor; publishing only
    /// the selected clip would make the two editing surfaces disagree.
    func updateZoomTimeAnimation(_ animation: ZoomAnimationClip) {
        let ownsInteraction = editorStore.interaction?.commandScope == .selection
            && editorStore.interaction?.selection == .zoom(animation.id)
        if !ownsInteraction {
            _ = editorStore.beginContinuousInteraction(
                commandScope: .selection,
                selection: .zoom(animation.id)
            )
        }
        editorStore.updateInteraction { project in
            guard let index = project.zoomAnimations.firstIndex(where: {
                $0.id == animation.id
            }) else { return }
            project.zoomAnimations[index] = animation
            for patch in EditorTimelineMath.exitNormalizations(
                afterEditing: animation.id,
                among: project.zoomAnimations,
                defaultExit: project.motion.defaultZoomTransitionDuration
            ) {
                guard let patchIndex = project.zoomAnimations.firstIndex(where: {
                    $0.id == patch.id
                }) else { continue }
                project.zoomAnimations[patchIndex] = patch
            }
            EditorTimelineAuthoredOrder.normalize(&project.timeline.zoomClips)
        }
        if !ownsInteraction {
            commitZoomTimeEditing()
        }
    }

    func updateZoomAnimation(_ animation: ZoomAnimationClip) {
        if editorStore.interaction?.commandScope == .selection,
           editorStore.interaction?.selection == .zoom(animation.id) {
            editorStore.updateInteraction { project in
                guard let index = project.zoomAnimations.firstIndex(where: {
                    $0.id == animation.id
                }) else { return }
                project.zoomAnimations[index] = animation
            }
            return
        }
        do {
            try editorStore.replaceZoom(animation, actionName: "调整缩放")
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Reuse the selected clip's authored magnification without flattening
    /// every clip's timing or focal point. Applying those spatial/timing
    /// values globally would move automatic cursor-follow zooms to one spot
    /// and could create overlapping return transitions.
    func applySelectedZoomScaleToAll(_ scale: Double) {
        let resolvedScale = min(max(scale.isFinite ? scale : 1.6, 1), 6)
        var timeline = editorStore.project.timeline
        for index in timeline.zoomClips.indices {
            timeline.zoomClips[index].scale = resolvedScale
        }
        do {
            var motion = editorStore.sceneEditingProject.motion
            motion.defaultZoomScale = resolvedScale
            try editorStore.performBatch([
                ProjectCommand.replacingTimeline(in: editorStore.project, with: timeline),
                ProjectCommand.replacingMotion(in: editorStore.project, with: motion),
            ], actionName: "统一全部缩放级别")
            AppPreferences.rememberZoomCreationScale(resolvedScale)
        } catch {
            onError(error.localizedDescription)
        }
    }
}

/// 用户保存的摄像头+录屏组合布局预设（存 UserDefaults，按名称去重）。
struct SavedLayoutPreset: Codable, Equatable {
    var name: String
    var layout: CameraLayoutMode
    var cameraPosition: NormalizedPoint
    var cameraSize: Double
    var cameraRoundness: Double
    var screenPosition: NormalizedPoint
    var screenScale: Double
}
