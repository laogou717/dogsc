import Foundation
import RecorderCore
import SwiftUI

// MARK: - Inspector scope

struct MotionInspectorScopeHeader: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    var statusTitle: String? = nil
    var showsContextHeader = true
    let addTitle: String
    let onAdd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if showsContextHeader {
                HStack(spacing: 8) {
                    EditorSymbolLabel(appLocalized(title), systemImage: "rectangle.stack")
                        .font(.appUI(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                    Spacer(minLength: 4)
                    Text(appLocalized(statusTitle ?? "初始状态"))
                        .font(.appUI(size: 10, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            EditorTheme.chrome(0.07),
                            in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.mark, style: .continuous)
                        )
                }
            }

            Button(action: onAdd) {
                EditorSymbolLabel(appLocalized(addTitle), systemImage: "plus.circle.fill")
                    .font(.appUI(size: 11, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.editorQuiet)
            .appButtonKeyboardFocus(
                in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous),
                color: EditorTheme.panelSurface.opacity(0.65)
            )
            .accessibilityIdentifier("motion.add-at-playhead")
            .onKeyPress(keys: [.return], phases: .down) { press in
                guard isEnabled,
                      press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                    return .ignored
                }
                onAdd()
                return .handled
            }
        }
        .padding(11)
        .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous))
    }
}

// MARK: - Screen motion

struct ScreenMotionTargetInspector: View {
    @State private var referenceFrame: NSImage?
    let editorStore: EditorStore
    @ObservedObject private var timelinePreview: EditorTimelineInteractionState
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    let sourcePixelSize: CGSize
    let hasPointerEvents: Bool
    let clipID: UUID
    let showsTiming: Bool
    let onError: (String) -> Void

    init(
        editorStore: EditorStore,
        mediaSession: EditorMediaSession,
        playbackController: EditorPlaybackController,
        sourcePixelSize: CGSize,
        hasPointerEvents: Bool,
        clipID: UUID,
        showsTiming: Bool = false,
        onError: @escaping (String) -> Void
    ) {
        self.editorStore = editorStore
        _timelinePreview = ObservedObject(wrappedValue: editorStore.timelinePreview)
        self.mediaSession = mediaSession
        self.playbackController = playbackController
        self.sourcePixelSize = sourcePixelSize
        self.hasPointerEvents = hasPointerEvents
        self.clipID = clipID
        self.showsTiming = showsTiming
        self.onError = onError
    }

    private var clip: ScreenMotionClip? {
        editorStore.previewProject.timeline.screenMotionClips.first { $0.id == clipID }
    }

    private func focusSampleTime(for clip: ScreenMotionClip) -> TimeInterval {
        let time = playbackController.outputTime
        if time >= clip.timing.startTime && time < clip.timing.effectEndTime {
            return time
        }
        return clip.timing.startTime
    }

    private func trackingReference(_ clip: ScreenMotionClip) -> NormalizedPoint? {
        guard clip.origin == .automatic else { return nil }
        return editorStore.previewProject.trackingReference(
            for: clip, at: focusSampleTime(for: clip), pointer: mediaSession.mediaPlan?.pointer
        )
    }

    private func displayedFocusBinding(for clip: ScreenMotionClip) -> Binding<NormalizedPoint> {
        Binding(
            get: {
                guard let current = self.clip else { return clip.target.position }
                return current.resolvedTarget(automaticFocus: trackingReference(current)).position
            },
            set: { point in
                guard let current = self.clip else { return }
                let reference = trackingReference(current)
                updateDraft { $0.positionAnchor(point, trackingAt: reference) }
            }
        )
    }

    private var entranceBinding: Binding<ScreenEntrance?> {
        Binding(get: { clip?.entrance }, set: { direction in
            var updated = editorStore.project
            guard let index = updated.timeline.screenMotionClips.firstIndex(where: { $0.id == clipID }),
                  updated.timeline.screenMotionClips[index].entrance != direction else { return }
            updated.timeline.screenMotionClips[index].entrance = direction
            if direction != nil {
                var timing = updated.timeline.screenMotionClips[index].timing
                if timing.leadInDuration < 0.001 {
                    timing.leadInDuration = min(1, timing.duration)
                    timing.preferredLeadInDuration = timing.leadInDuration
                }
                timing.leadInProgressOffset = 0
                updated.timeline.screenMotionClips[index].timing = timing
            }
            do {
                try editorStore.replaceProject(with: updated, actionName: "更换屏幕入场方向")
            } catch { onError(error.localizedDescription) }
        })
    }

    private var dynamicTiltBinding: Binding<Bool> {
        Binding(
            get: { clip?.dynamicTilt ?? false },
            set: { enabled in
                guard let index = editorStore.project.timeline.screenMotionClips.firstIndex(where: { $0.id == clipID }),
                      editorStore.project.timeline.screenMotionClips[index].dynamicTilt != enabled
                else { return }
                var updated = editorStore.project
                updated.timeline.screenMotionClips[index].dynamicTilt = enabled
                do {
                    try editorStore.replaceProject(with: updated, actionName: "切换屏幕 3D 随动倾斜")
                } catch {
                    onError(error.localizedDescription)
                }
            }
        )
    }

    private var paceModeBinding: Binding<MotionPaceMode> {
        Binding(
            get: { clip?.paceMode ?? .hold },
            set: { mode in
                guard let index = editorStore.project.timeline.screenMotionClips.firstIndex(where: { $0.id == clipID }),
                      editorStore.project.timeline.screenMotionClips[index].paceMode != mode
                else { return }
                var updated = editorStore.project
                updated.timeline.screenMotionClips[index].paceMode = mode
                do {
                    try editorStore.replaceProject(with: updated, actionName: "切换屏幕 3D 推进方式")
                } catch {
                    onError(error.localizedDescription)
                }
            }
        )
    }

    var body: some View {
        if let clip {
            VStack(alignment: .leading, spacing: 14) {
                if showsTiming {
                    EditorInspectorSection("动画时间", icon: .clock) {
                        EditorSegmentedControl(
                            options: MotionPaceMode.allCases,
                            title: { appLocalized($0.rawValue) },
                            selection: paceModeBinding
                        )
                        MotionTimingControls(
                            timing: clip.timing,
                            maximumDuration: maximumDuration,
                            resetTransition: editorStore.project.motion.defaultZoomTransitionDuration,
                            resetDuration: EditorTimelineMath.defaultMotionDuration(timelineDuration: editorStore.outputDuration()),
                            showsHeader: false,
                            paceMode: clip.paceMode,
                            onDurationChanged: { value in updateDraft { $0.timing.duration = value } },
                            onDurationEnded: { commitDraft(actionName: "调整屏幕 3D 时长") },
                            onDurationCancelled: { editorStore.cancelInteraction() },
                            onLeadInChanged: { value in updateDraft {
                            $0.timing.leadInDuration = value
                            $0.timing.preferredLeadInDuration = value
                            $0.timing.leadInProgressOffset = 0
                        } },
                            onLeadInEnded: { commitDraft(actionName: "调整屏幕 3D 过渡") },
                            onLeadInCancelled: { editorStore.cancelInteraction() },
                            onReturnChanged: { value in updateDraft {
                                $0.timing.returnDuration = value
                                $0.timing.preferredReturnDuration = value
                                $0.timing.returnProgressOffset = 0
                            } },
                            onReturnEnded: { commitDraft(actionName: "调整屏幕 3D 退场") },
                            onReturnCancelled: { editorStore.cancelInteraction() },
                            onDurationTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 时长") },
                            onLeadInTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 过渡") },
                            onReturnTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 退场") }
                        )
                    }

                    EditorInspectorSection("画外入场", icon: .move) {
                        EditorSegmentedControl(
                            options: [nil] + ScreenEntrance.allCases.map(Optional.some),
                            title: { $0?.rawValue ?? "关闭" },
                            selection: entranceBinding
                        )
                    }
                } else {
                    EditorInspectorSection("空间姿态", icon: .cube) {
                        MotionValueSlider(
                            title: "目标大小",
                            value: clip.target.scale,
                            range: 0.25...4,
                            resetValue: ScreenMotionState().scale,
                            valueText: EditorSliderValueFormat.compact(clip.target.scale, unit: "×"),
                            formatValue: { EditorSliderValueFormat.compact($0, unit: "×") },
                            inputFormat: .multiplier,
                            onChanged: { value in updateDraft { $0.target.scale = value } },
                            onEditingEnded: { commitDraft(actionName: "调整屏幕 3D 大小") },
                            onEditingCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 大小") }
                        )
                        EditorTiltPad(
                            rotationX: clip.target.rotationX,
                            rotationY: clip.target.rotationY,
                            onChanged: { x, y in
                                updateDraft {
                                    $0.target.rotationX = x
                                    $0.target.rotationY = y
                                }
                            },
                            onEnded: { commitDraft(actionName: "调整屏幕 3D 倾斜") },
                            onCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 倾斜") },
                            rotationZ: clip.target.rotationZ,
                            onZChanged: { z in updateDraft { $0.target.rotationZ = z } },
                            referenceFrame: referenceFrame
                        )

                        EditorDisclosure(
                            "平面旋转与透视",
                            detail: String(
                                format: appLocalized("Z %@ · 透视 %@"),
                                EditorSliderValueFormat.compact(clip.target.rotationZ, unit: "°", digits: 1),
                                EditorSliderValueFormat.compact(clip.target.perspective)
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 11) {
                                if clip.origin == .automatic {
                                    EditorToggle(isOn: dynamicTiltBinding, title: "姿态随焦点微倾")
                                        .disabled(!hasPointerEvents)
                                        .help(appLocalized("开启后，3D 倾斜角度会随鼠标焦点轻微摆动"))
                                }
                                MotionValueSlider(
                                    title: "平面旋转",
                                    value: clip.target.rotationZ,
                                    range: -EditorTiltPad.maximumZ...EditorTiltPad.maximumZ,
                                    resetValue: ScreenMotionState().rotationZ,
                                    valueText: EditorSliderValueFormat.compact(clip.target.rotationZ, unit: "°", digits: 1),
                                    formatValue: { EditorSliderValueFormat.compact($0, unit: "°", digits: 1) },
                                    inputFormat: .decimal1,
                                    onChanged: { value in updateDraft { $0.target.rotationZ = value } },
                                    onEditingEnded: { commitDraft(actionName: "调整屏幕平面旋转") },
                                    onEditingCancelled: { editorStore.cancelInteraction() },
                                    onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕平面旋转") }
                                )
                                MotionValueSlider(
                                    title: "透视强度",
                                    value: clip.target.perspective,
                                    range: 0...2,
                                    resetValue: ScreenMotionState().perspective,
                                    valueText: EditorSliderValueFormat.compact(clip.target.perspective),
                                    formatValue: { EditorSliderValueFormat.compact($0) },
                                    inputFormat: .decimal2,
                                    onChanged: { value in updateDraft { $0.target.perspective = value } },
                                    onEditingEnded: { commitDraft(actionName: "调整屏幕透视") },
                                    onEditingCancelled: { editorStore.cancelInteraction() },
                                    onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕透视") }
                                )
                            }
                        }
                    }

                    EditorInspectorSection("取景位置", icon: .grid) {
                        ZoomFocusMap(
                            mediaSession: mediaSession,
                            outputTime: focusSampleTime(for: clip),
                            sourcePixelSize: sourcePixelSize,
                            focus: displayedFocusBinding(for: clip),
                            refreshesDuringPlayback: clip.origin == .automatic,
                            isPlaying: playbackController.isPlaying,
                            onEditingChanged: { editing in
                                if !editing {
                                    commitDraft(actionName: "调整屏幕 3D 锚点")
                                }
                            },
                            onEditingCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整屏幕 3D 锚点") },
                            onReferenceFrame: { referenceFrame = $0 }
                        )

                        if clip.origin == .automatic {
                            EditorInfoNote(
                                systemImage: "cursorarrow.motionlines",
                                lines: [
                                    appLocalized(
                                        hasPointerEvents
                                            ? "拖动锚点调整构图，鼠标移出跟随范围后再平移。"
                                            : "当前录制没有鼠标轨迹 · 保持固定锚点"
                                    )
                                ]
                            )
                        }
                    }
                }

                motionFooter(
                    baseTitle: "返回屏幕初始状态",
                    onBase: { editorStore.selection = .screen },
                    onDelete: deleteClip
                )
            }
        } else {
            EditorInspectorEmptyState(
                title: "动画已不存在",
                detail: "它可能已在时间线中删除或被撤销。",
                systemImage: "cube.transparent",
                actionTitle: "返回屏幕初始状态",
                action: { editorStore.selection = .screen }
            )
        }
    }

    private var maximumDuration: Double {
        MotionInspectorLogic.maximumScreenDuration(
            after: clipID,
            in: editorStore.project.timeline,
            fallback: 3
        )
    }

    private func beginDraftIfNeeded() {
        let selection = EditorSelection.screenMotion(clipID)
        guard editorStore.interaction?.selection != selection else { return }
        editorStore.cancelInteraction()
        editorStore.beginInteraction(tool: .editScreenMotion, selection: selection)
    }

    private func updateTextDraftValidity(_ isValid: Bool, actionName: String) {
        if isValid { beginDraftIfNeeded() }
        updateEditorTextPreviewValidity(
            store: editorStore, isValid: isValid,
            commandScope: .selection, selection: .screenMotion(clipID),
            actionName: actionName
        )
    }

    private func updateDraft(_ update: @escaping (inout ScreenMotionClip) -> Void) {
        beginDraftIfNeeded()
        editorStore.updateInteraction { project in
            guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == clipID }) else {
                return
            }
            update(&project.timeline.screenMotionClips[index])
        }
    }

    private func commitDraft(actionName: String) {
        do {
            try editorStore.commitInteraction(actionName: actionName)
        } catch {
            editorStore.cancelInteraction()
            onError(error.localizedDescription)
        }
    }

    private func deleteClip() {
        do {
            try editorStore.removeScreenMotion(id: clipID)
            editorStore.selection = .screen
        } catch {
            onError(error.localizedDescription)
        }
    }
}

// MARK: - Camera motion

struct CameraMotionTargetInspector: View {
    let editorStore: EditorStore
    @ObservedObject private var timelinePreview: EditorTimelineInteractionState
    let clipID: UUID
    let onError: (String) -> Void

    init(editorStore: EditorStore, clipID: UUID, onError: @escaping (String) -> Void) {
        self.editorStore = editorStore
        _timelinePreview = ObservedObject(wrappedValue: editorStore.timelinePreview)
        self.clipID = clipID
        self.onError = onError
    }

    private var clip: CameraMotionClip? {
        editorStore.previewProject.timeline.cameraMotionClips.first { $0.id == clipID }
    }

    private var targetIsVisible: Bool {
        (clip?.target.opacity ?? 0) > 0.001
    }

    var body: some View {
        if let clip {
            VStack(alignment: .leading, spacing: 13) {
                EditorInspectorSection("目标状态", icon: .target) {
                    EditorToggle(
                        isOn: Binding(
                            get: { targetIsVisible },
                            set: { visible in
                                replaceImmediately { $0.target.opacity = visible ? 1 : 0 }
                            }
                        ),
                        title: "显示摄像头"
                    )
                    MotionValueSlider(
                        title: "不透明度",
                        value: clip.target.opacity,
                        range: 0...1,
                        resetValue: CameraMotionState().opacity,
                        valueText: String(format: "%.0f%%", clip.target.opacity * 100),
                        formatValue: { String(format: "%.0f%%", $0 * 100) },
                        inputFormat: .percent,
                        onChanged: { value in updateDraft { $0.target.opacity = value } },
                        onEditingEnded: { commitDraft(actionName: "调整摄像运动透明度") },
                        onEditingCancelled: { editorStore.cancelInteraction() },
                        onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动透明度") }
                    )

                    if targetIsVisible {
                        EditorSegmentedControl(
                            options: CameraTargetLayoutChoice.allCases,
                            title: { $0 == .shape ? "形状" : "全屏" },
                            selection: layoutChoiceBinding
                        )
                        .accessibilityIdentifier("camera-motion.layout")

                        if case .shape = clip.target.layout {
                            CameraShapeIconPicker(
                                selection: shapeBinding.wrappedValue,
                                onSelect: { shapeBinding.wrappedValue = $0 }
                            )
                        }
                    } else {
                        Text("原地淡出")
                            .font(.appUI(size: 10))
                            .foregroundStyle(EditorTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if targetIsVisible, case .shape = clip.target.layout {
                    EditorInspectorSection("位置与尺寸", icon: .move) {
                        EditorPositionPad(
                            title: "目标位置",
                            point: clip.target.position,
                            onChanged: { point in updateDraft { $0.target.position = point } },
                            onEnded: { commitDraft(actionName: "调整摄像运动位置") },
                            onCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动位置") }
                        )

                        MotionValueSlider(
                            title: "目标大小",
                            value: clip.target.size,
                            range: 0.05...1,
                            resetValue: CameraMotionState().size,
                            valueText: String(format: "%.0f%%", clip.target.size * 100),
                            formatValue: { String(format: "%.0f%%", $0 * 100) },
                            inputFormat: .percent,
                            onChanged: { value in updateDraft { $0.target.size = value } },
                            onEditingEnded: { commitDraft(actionName: "调整摄像运动大小") },
                            onEditingCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动大小") }
                        )

                        if case let .shape(shape) = clip.target.layout, shape != .circle {
                            MotionValueSlider(
                                title: "圆角",
                                value: clip.target.roundness,
                                range: 0...1,
                                resetValue: CameraMotionState().roundness,
                                valueText: String(format: "%.0f%%", clip.target.roundness * 100),
                                formatValue: { String(format: "%.0f%%", $0 * 100) },
                                inputFormat: .percent,
                                onChanged: { value in updateDraft { $0.target.roundness = value } },
                                onEditingEnded: { commitDraft(actionName: "调整摄像运动圆角") },
                                onEditingCancelled: { editorStore.cancelInteraction() },
                                onTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动圆角") }
                            )
                        }
                    }
                }

                EditorInspectorSection("动画时间", icon: .clock) {
                    MotionTimingControls(
                        timing: clip.timing,
                        maximumDuration: maximumDuration,
                        resetTransition: editorStore.project.motion.defaultZoomTransitionDuration,
                        resetDuration: EditorTimelineMath.defaultMotionDuration(timelineDuration: editorStore.outputDuration()),
                        showsHeader: false,
                        onDurationChanged: { value in updateDraft { $0.timing.duration = value } },
                        onDurationEnded: { commitDraft(actionName: "调整摄像运动时长") },
                        onDurationCancelled: { editorStore.cancelInteraction() },
                        onLeadInChanged: { value in updateDraft {
                        $0.timing.leadInDuration = value
                        $0.timing.preferredLeadInDuration = value
                        $0.timing.leadInProgressOffset = 0
                    } },
                        onLeadInEnded: { commitDraft(actionName: "调整摄像运动过渡") },
                        onLeadInCancelled: { editorStore.cancelInteraction() },
                        onDurationTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动时长") },
                        onLeadInTextPreviewValidityChanged: { updateTextDraftValidity($0, actionName: "调整摄像运动过渡") }
                    )
                }

                motionFooter(
                    baseTitle: "返回摄像头初始状态",
                    onBase: { editorStore.selection = .camera },
                    onDelete: deleteClip
                )
            }
        } else {
            EditorInspectorEmptyState(
                title: "动画已不存在",
                detail: "它可能已在时间线中删除或被撤销。",
                systemImage: "video.fill",
                actionTitle: "返回摄像头初始状态",
                action: { editorStore.selection = .camera }
            )
        }
    }

    private var maximumDuration: Double {
        MotionInspectorLogic.maximumCameraDuration(
            after: clipID,
            in: editorStore.project.timeline,
            fallback: 3
        )
    }

    private var layoutChoiceBinding: Binding<CameraTargetLayoutChoice> {
        Binding(
            get: {
                guard let clip else { return .shape }
                if case .fullscreen = clip.target.layout { return .fullscreen }
                return .shape
            },
            set: { choice in
                replaceImmediately { clip in
                    switch choice {
                    case .fullscreen:
                        clip.target.layout = .fullscreen
                    case .shape:
                        clip.target.layout = .shape(editorStore.project.camera.shape)
                    }
                }
            }
        )
    }

    private var shapeBinding: Binding<CameraShape> {
        Binding(
            get: {
                guard let clip, case let .shape(shape) = clip.target.layout else {
                    return editorStore.project.camera.shape
                }
                return shape
            },
            set: { shape in replaceImmediately { $0.target.layout = .shape(shape) } }
        )
    }

    private func beginDraftIfNeeded() {
        let selection = EditorSelection.cameraMotion(clipID)
        guard editorStore.interaction?.selection != selection else { return }
        editorStore.cancelInteraction()
        editorStore.beginInteraction(tool: .editCameraMotion, selection: selection)
    }

    private func updateTextDraftValidity(_ isValid: Bool, actionName: String) {
        if isValid { beginDraftIfNeeded() }
        updateEditorTextPreviewValidity(
            store: editorStore, isValid: isValid,
            commandScope: .selection, selection: .cameraMotion(clipID),
            actionName: actionName
        )
    }

    private func updateDraft(_ update: @escaping (inout CameraMotionClip) -> Void) {
        beginDraftIfNeeded()
        editorStore.updateInteraction { project in
            guard let index = project.timeline.cameraMotionClips.firstIndex(where: { $0.id == clipID }) else {
                return
            }
            update(&project.timeline.cameraMotionClips[index])
        }
    }

    private func commitDraft(actionName: String) {
        do {
            try editorStore.commitInteraction(actionName: actionName)
        } catch {
            editorStore.cancelInteraction()
            onError(error.localizedDescription)
        }
    }

    private func replaceImmediately(_ update: (inout CameraMotionClip) -> Void) {
        guard var clip = editorStore.project.timeline.cameraMotionClips.first(where: { $0.id == clipID }) else {
            return
        }
        update(&clip)
        do {
            try editorStore.replaceCameraMotion(clip, actionName: "调整摄像运动")
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func deleteClip() {
        do {
            try editorStore.removeCameraMotion(id: clipID)
            editorStore.selection = .camera
        } catch {
            onError(error.localizedDescription)
        }
    }
}

// MARK: - Shared motion controls

enum CameraTargetLayoutChoice: String, CaseIterable, Hashable {
    case shape
    case fullscreen
}

struct MotionValueSlider: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let resetValue: Double
    let valueText: String
    let formatValue: (Double) -> String
    let inputFormat: EditorSliderValueFormat
    let onChanged: @MainActor @Sendable (Double) -> Void
    let onEditingEnded: @MainActor @Sendable () -> Void
    let onEditingCancelled: @MainActor @Sendable () -> Void
    var onTextPreviewValidityChanged: @MainActor @Sendable (Bool) -> Void = { _ in }

    @State private var isSliderEditing = false
    @State private var isTextEditing = false
    @State private var hasTextPreview = false

    var body: some View { slimBody }

    private var slimBody: some View {
        EditorSliderRowLayout {
            Text(appLocalized(title)).font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            EditorInspectorParameterReadout(
                title: title,
                valueText: valueText,
                isEditing: isSliderEditing || isTextEditing,
                editConfiguration: EditorInspectorParameterEditConfiguration(
                    draftText: inputFormat.editingText(for: value),
                    onBegin: beginTextEditing,
                    onPreview: previewTextValue,
                    onCommit: commitTextEditing,
                    onCancel: cancelTextEditing
                ),
                showsTitle: false,
                isEmbedded: false
            )
            .frame(width: EditorPropertyRowMetrics.valueWidth, height: EditorPropertyRowMetrics.headHeight, alignment: .trailing)
            EditorSlider(
                value: Binding(
                    get: { value },
                    set: { newValue in onChanged(newValue) }
                ),
                range: range,
                resetValue: resetValue,
                title: nil,
                formatValue: formatValue,
                showsFloatingValue: false,
                scale: inputFormat.sliderScale(in: range),
                onEditingChanged: { editing in
                    isSliderEditing = editing
                    if !editing {
                        onEditingEnded()
                    }
                }
            )
            .disabled(isTextEditing)
            .accessibilityLabel(appLocalized(title))
            .accessibilityValue(valueText)
        }
    }

    private func beginTextEditing() {
        isTextEditing = true
        hasTextPreview = false
    }

    private func previewTextValue(_ text: String) -> Bool {
        guard let parsed = inputFormat.value(from: text) else {
            onTextPreviewValidityChanged(false)
            return false
        }
        onTextPreviewValidityChanged(true)
        hasTextPreview = true
        onChanged(min(max(parsed, range.lowerBound), range.upperBound))
        return true
    }

    private func commitTextEditing() {
        isTextEditing = false
        if hasTextPreview {
            onEditingEnded()
        }
        hasTextPreview = false
    }

    private func cancelTextEditing() {
        isTextEditing = false
        if hasTextPreview {
            onEditingCancelled()
        }
        hasTextPreview = false
    }
}

struct MotionTimingControls: View {
    let timing: TransitionTiming
    let maximumDuration: Double
    let resetTransition: Double
    let resetDuration: Double
    var showsHeader = true
    var paceMode: MotionPaceMode = .hold
    let onDurationChanged: @MainActor @Sendable (Double) -> Void
    let onDurationEnded: @MainActor @Sendable () -> Void
    let onDurationCancelled: @MainActor @Sendable () -> Void
    let onLeadInChanged: @MainActor @Sendable (Double) -> Void
    let onLeadInEnded: @MainActor @Sendable () -> Void
    let onLeadInCancelled: @MainActor @Sendable () -> Void
    var onReturnChanged: (@MainActor @Sendable (Double) -> Void)? = nil
    var onReturnEnded: (@MainActor @Sendable () -> Void)? = nil
    var onReturnCancelled: (@MainActor @Sendable () -> Void)? = nil
    var onDurationTextPreviewValidityChanged: @MainActor @Sendable (Bool) -> Void = { _ in }
    var onLeadInTextPreviewValidityChanged: @MainActor @Sendable (Bool) -> Void = { _ in }
    var onReturnTextPreviewValidityChanged: @MainActor @Sendable (Bool) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if showsHeader {
                Divider().overlay(dividerColor)
            }
            HStack {
                if showsHeader {
                    EditorSymbolLabel("过渡", systemImage: "waveform.path")
                        .font(.appUI(size: 11, weight: .semibold))
                } else {
                    Text("开始位置")
                        .font(.appUI(size: 11))
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                Spacer()
                Text(MotionInspectorLogic.timecode(timing.startTime))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
            if paceMode == .hold {
                MotionValueSlider(
                    title: "过渡时长",
                    value: min(timing.leadInDuration, timing.duration),
                    range: 0...max(timing.duration, 0),
                    resetValue: resetTransition,
                    valueText: EditorSliderValueFormat.compact(min(timing.leadInDuration, timing.duration), unit: "s"),
                    formatValue: { EditorSliderValueFormat.compact($0, unit: "s") },
                    inputFormat: .seconds,
                    onChanged: { value in onLeadInChanged(value) },
                    onEditingEnded: { onLeadInEnded() },
                    onEditingCancelled: { onLeadInCancelled() },
                    onTextPreviewValidityChanged: onLeadInTextPreviewValidityChanged
                )
            }
            MotionValueSlider(
                title: "时长",
                value: timing.duration,
                range: 0.08...max(maximumDuration, 0.08),
                resetValue: resetDuration,
                valueText: EditorSliderValueFormat.compact(timing.duration, unit: "s"),
                formatValue: { EditorSliderValueFormat.compact($0, unit: "s") },
                inputFormat: .seconds,
                onChanged: { value in onDurationChanged(value) },
                onEditingEnded: { onDurationEnded() },
                onEditingCancelled: { onDurationCancelled() },
                onTextPreviewValidityChanged: onDurationTextPreviewValidityChanged
            )
            if let onReturnChanged, let onReturnEnded, let onReturnCancelled {
                MotionValueSlider(
                    title: "退场时长",
                    value: min(max(timing.returnDuration, 0), 3),
                    range: 0...3,
                    resetValue: resetTransition,
                    valueText: EditorSliderValueFormat.compact(min(max(timing.returnDuration, 0), 3), unit: "s"),
                    formatValue: { EditorSliderValueFormat.compact($0, unit: "s") },
                    inputFormat: .seconds,
                    onChanged: { value in onReturnChanged(value) },
                    onEditingEnded: { onReturnEnded() },
                    onEditingCancelled: { onReturnCancelled() },
                    onTextPreviewValidityChanged: onReturnTextPreviewValidityChanged
                )
            }
            if paceMode == .slowPush {
                Text(appLocalized("开头自动衔接前段或原始画面，整段缓缓推进至终点（退场设 0s 可保持到结尾）"))
                    .font(.appUI(size: 10.5))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if timing.duration - timing.leadInDuration > 0.01 {
                Text("过渡完成后保持 \(EditorSliderValueFormat.compact(timing.duration - min(timing.leadInDuration, timing.duration)))s")
                    .font(.appUI(size: 10))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
        }
    }
}

@MainActor
@ViewBuilder
private func motionFooter(
    baseTitle: String,
    onBase: @escaping () -> Void,
    onDelete: @escaping () -> Void
) -> some View {
    HStack(spacing: 8) {
        Button(action: onBase) {
            EditorSymbolLabel(appLocalized(baseTitle), systemImage: "chevron.left")
        }
            .buttonStyle(.editorGhost)
            .foregroundStyle(EditorTheme.secondaryText)
            .controlSize(.small)
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.compact, style: .continuous))
        Spacer(minLength: 4)
        Button(role: .destructive, action: onDelete) {
            EditorSymbol("trash", size: 14)
        }
        .buttonStyle(.editorDestructiveIcon)
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 6))
        .help("删除该动画")
    }
}

// MARK: - Pure interaction math

enum MotionInspectorLogic {
    /// Both insertion paths and the inspector illustration start from the
    /// same shot. A saved user pose always takes precedence.
    static func screenClip(timing: TransitionTiming, style: ScreenMotionCreationStyle?, canvas: CanvasStyle) -> ScreenMotionClip {
        if let style { return style.clip(timing: timing) }
        let target = ScreenMotionState(position: .init(x: 0.5, y: 0.5),
            scale: min(4, canvas.contentScale * 1.22), rotationX: -7.5, rotationY: 11, rotationZ: 2.2)
        return ScreenMotionClip(timing: timing, target: target)
    }

    /// 在播放头新建摄像运动时的起始目标：画面上此刻的姿态。基准取这一刻的
    /// 逐片段摄像头（和渲染同一个函数），否则落在带独立摄像头的片段上新建，
    /// 片段一开始就会跳回全片姿态。
    static func cameraTarget(at time: TimeInterval, in project: RecorderProject) -> CameraMotionState {
        let safeTime = max(time.isFinite ? time : 0, 0)
        let base = project.cameraMotionBase(atOutputTime: safeTime)
        var latest: CameraMotionClip?
        for clip in project.timeline.cameraMotionClips
        where clip.timing.startTime <= safeTime {
            if latest == nil || motionOrder(latest!, clip) {
                latest = clip
            }
        }
        return latest?.target ?? base
    }

    static func maximumScreenDuration(
        after clipID: UUID,
        in timeline: ProjectTimeline,
        fallback: Double
    ) -> Double {
        maximumDuration(
            after: clipID,
            clips: timeline.screenMotionClips,
            identity: { ($0.id, $0.timing) },
            fallback: fallback
        )
    }

    static func maximumCameraDuration(
        after clipID: UUID,
        in timeline: ProjectTimeline,
        fallback: Double
    ) -> Double {
        maximumDuration(
            after: clipID,
            clips: timeline.cameraMotionClips,
            identity: { ($0.id, $0.timing) },
            fallback: fallback
        )
    }

    static func timecode(_ time: TimeInterval) -> String {
        let safe = max(time.isFinite ? time : 0, 0)
        return String(format: "%02d:%05.2f", Int(safe) / 60, safe.truncatingRemainder(dividingBy: 60))
    }

    private static func maximumDuration<Element>(
        after clipID: UUID,
        clips: [Element],
        identity: (Element) -> (UUID, TransitionTiming),
        fallback: Double
    ) -> Double {
        guard let current = clips.lazy.map(identity).first(where: { $0.0 == clipID }) else {
            return max(fallback, 0.08)
        }
        var successor: (UUID, TransitionTiming)?
        for clip in clips {
            let candidate = identity(clip)
            guard candidate.0 != clipID,
                  motionTimingPrecedes(current, candidate) else { continue }
            if successor == nil || motionTimingPrecedes(candidate, successor!) {
                successor = candidate
            }
        }
        guard let successor else {
            return max(max(fallback, current.1.duration), 0.08)
        }
        return max(successor.1.startTime - current.1.startTime, 0.08)
    }

    private static func motionTimingPrecedes(
        _ lhs: (UUID, TransitionTiming),
        _ rhs: (UUID, TransitionTiming)
    ) -> Bool {
        lhs.1.startTime == rhs.1.startTime
            ? lhs.0.uuidString < rhs.0.uuidString
            : lhs.1.startTime < rhs.1.startTime
    }

    private static func motionOrder(_ lhs: CameraMotionClip, _ rhs: CameraMotionClip) -> Bool {
        lhs.timing.startTime == rhs.timing.startTime
            ? lhs.id.uuidString < rhs.id.uuidString
            : lhs.timing.startTime < rhs.timing.startTime
    }
}

/// 摄像头形状图标选择器：圆就是圆、方就是方，直接点图标，不用下拉菜单。
struct CameraShapeIconPicker: View {
    let selection: CameraShape
    let onSelect: (CameraShape) -> Void
    @Namespace private var shapeSelection

    private func icon(for shape: CameraShape) -> String {
        switch shape {
        case .square: return "square"
        case .horizontal: return "rectangle"
        case .vertical: return "rectangle.portrait"
        case .original: return "aspectratio"
        case .circle: return "circle"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(CameraShape.allCases) { shape in
                let isSelected = selection == shape
                Button {
                    onSelect(shape)
                } label: {
                    EditorSymbol(icon(for: shape), size: 17)
                        .font(.appUI(size: 13))
                        .foregroundStyle(
                            isSelected ? EditorTheme.primaryText : EditorTheme.secondaryText
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background {
                            if isSelected {
                                EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                                    .matchedGeometryEffect(id: "camera-shape", in: shapeSelection)
                            }
                        }
                }
                .buttonStyle(.editorThumbnail)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .help(appLocalized(shape.rawValue))
                .accessibilityLabel(String(format: appLocalized("%@：%@"), appLocalized("形状"), appLocalized(shape.rawValue)))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control + 2, style: .continuous))
        .animation(SpringMotion.standard, value: selection)
        .accessibilityElement(children: .contain)
    }
}
