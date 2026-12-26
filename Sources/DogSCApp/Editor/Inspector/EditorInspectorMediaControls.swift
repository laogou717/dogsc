import AppKit
import Foundation
import RecorderCore
import SwiftUI

extension EditorInspectorView {
    var cursorInspector: some View {
        let scene = editorStore.sceneEditingPreviewProject
        let cursor = scene.cursorStyle
        return VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            VStack(spacing: 8) {
                EditorToggle(isOn: cursorBinding(\.isVisible, actionName: "切换光标显示"), title: "显示光标")
                    .accessibilityIdentifier("editor.cursor.visibility")
                if cursor.isVisible {
                    EditorCursorStylePreview(style: cursor, motion: scene.motion)
                } else {
                    Text(appLocalized("预览和导出都不显示光标。"))
                        .font(EditorTypography.helper)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if cursor.isVisible {
                EditorInspectorSection("光标样式") {
                    CursorStyleGrid(assets: cursorAssets,
                                    selection: cursorBinding(\.assetID, actionName: "调整光标样式"))
                    sliderRow(
                        "大小",
                        value: cursorBinding(\.size, actionName: "调整光标大小"),
                        resetValue: CursorStyle().size,
                        range: 0.25...6,
                        format: .multiplier
                    )
                    EditorToggle(
                        isOn: cursorBinding(\.hideWhenIdle, actionName: "切换静止隐藏"),
                        title: "静止后隐藏"
                    )
                    if editorStore.sceneEditingPreviewProject.cursorStyle.hideWhenIdle {
                        sliderRow(
                            "静止隐藏延迟",
                            value: cursorBinding(\.idleDelay, actionName: "调整静止隐藏延迟"),
                            resetValue: CursorStyle().idleDelay,
                            range: 0.2...8,
                            format: .seconds
                        )
                    }
                }

                let styles: [CursorMotionStyle] = [.smooth, .medium, .rapid]
                let current = scene.motion.cursor
                // Old projects retain their exact curve until the user picks a new one.
                let previous = current == .none ? "线性" : current.rawValue
                EditorInspectorSection("移动手感", detail: styles.contains(current) ? nil : appLocalized(previous)) {
                    EditorSegmentedControl(
                        options: styles,
                        title: { $0.rawValue },
                        selection: motionBinding(\.cursor, actionName: "调整光标动画")
                    )

                    if current == .smooth {
                        EditorDisclosure(
                            "高级平滑参数",
                            detail: String(
                                format: appLocalized("质量 %@ · 刚度 %@ · 阻尼 %@"),
                                EditorSliderValueFormat.decimal1.text(for: editorStore.sceneEditingPreviewProject.motion.cursorSpringMass),
                                EditorSliderValueFormat.points.text(for: editorStore.sceneEditingPreviewProject.motion.cursorSpringStiffness),
                                EditorSliderValueFormat.points.text(for: editorStore.sceneEditingPreviewProject.motion.cursorSpringDamping)
                            )
                        ) {
                            VStack(spacing: 10) {
                                sliderRow(
                                    "光标质量",
                                    value: motionBinding(\.cursorSpringMass, actionName: "调整光标弹簧质量"),
                                    resetValue: MotionStyle().cursorSpringMass,
                                    range: 0.2...8,
                                    interactionScope: .motion,
                                    format: .decimal1
                                )
                                sliderRow(
                                    "光标刚度",
                                    value: motionBinding(\.cursorSpringStiffness, actionName: "调整光标弹簧刚度"),
                                    resetValue: MotionStyle().cursorSpringStiffness,
                                    range: 40...1_200,
                                    interactionScope: .motion,
                                    format: .points
                                )
                                sliderRow(
                                    "光标阻尼",
                                    value: motionBinding(\.cursorSpringDamping, actionName: "调整光标弹簧阻尼"),
                                    resetValue: MotionStyle().cursorSpringDamping,
                                    range: 4...220,
                                    interactionScope: .motion,
                                    format: .points
                                )
                            }
                        }
                    }
                }
                EditorInspectorSection("点击反馈") {
                    let style = editorStore.sceneEditingPreviewProject.cursorStyle
                    let defaultColor = CursorAssetLibrary.resolvedAsset(for: style.assetID)?.metrics.clickColor
                        ?? CursorAssetLibrary.defaultClickColor
                    CursorClickEffectStylePicker(
                        selection: style.clickEffectStyle, color: Color(hex: style.clickColor ?? defaultColor),
                        onSelect: { newStyle in
                            var style = editorStore.sceneEditingProject.cursorStyle
                            style.clickEffectStyle = newStyle
                            performEditorCommand {
                                try editorStore.replaceCursor(with: style, actionName: "调整点击动画样式")
                            }
                        }
                    )

                    EditorToggle(
                        isOn: cursorBinding(\.pressesOnClick, actionName: "切换按下缩放"),
                        title: "按下缩放"
                    )

                    if editorStore.sceneEditingPreviewProject.cursorStyle.clickEffectStyle != .none {
                        CursorClickColorPicker(
                            editorStore: editorStore,
                            selectedColor: editorStore.sceneEditingPreviewProject.cursorStyle.clickColor,
                            defaultColor: defaultColor,
                            onError: onError,
                            onSelect: { newColor in
                                var style = editorStore.sceneEditingProject.cursorStyle
                                style.clickColor = newColor
                                performEditorCommand {
                                    try editorStore.replaceCursor(with: style, actionName: "调整点击动画颜色")
                                }
                            }
                        )

                        sliderRow(
                            "不透明度",
                            value: cursorBinding(\.clickOpacity, actionName: "调整点击不透明度"),
                            resetValue: CursorStyle().clickOpacity,
                            range: 0.1...1.0,
                            format: .percent
                        )

                        sliderRow(
                            "范围",
                            value: cursorBinding(\.clickScale, actionName: "调整点击动画大小"),
                            resetValue: CursorStyle().clickScale,
                            range: 0.5...2.0,
                            format: .multiplier
                        )
                    }
                }

                if playheadSourceID.flatMap({ editorStore.previewProject.source($0)?.media.pointerEvents }) != nil {
                    EditorDisclosure("时间对齐", detail: cursorTimingLabel) {
                        EditorNumericStepControl(
                            "光标偏移",
                            valueText: String(format: "%+.0f ms", cursorTimingAdvance * 1_000),
                            canDecrease: cursorTimingAdvance > -1,
                            canIncrease: cursorTimingAdvance < 1,
                            onDecrease: { adjustCursorTiming(by: -0.010) },
                            onIncrease: { adjustCursorTiming(by: 0.010) },
                            repeatsSteps: false
                        )
                        HStack(spacing: 8) {
                            Button("提前 0.1 秒") { adjustCursorTiming(by: 0.100) }
                                .frame(maxWidth: .infinity)
                            Button("延后 0.1 秒") { adjustCursorTiming(by: -0.100) }
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.editorQuiet)
                        HStack {
                            Text("光标比画面早出现时选延后")
                                .font(EditorTypography.helper)
                                .foregroundStyle(EditorTheme.tertiaryText)
                            Spacer(minLength: 4)
                            Button("归零") { adjustCursorTiming(by: -cursorTimingAdvance) }
                                .buttonStyle(.editorGhost)
                                .disabled(abs(cursorTimingAdvance) < 0.000_5)
                                .help("归零光标时间偏移")
                        }
                    }
                }
            }
        }
    }

    private var cursorTimingAdvance: TimeInterval {
        guard let reference = playheadSourceID.flatMap({ editorStore.previewProject.source($0)?.media.pointerEvents }) else { return 0 }
        return reference.sourceStartTime - reference.startOffset
    }

    private var cursorTimingLabel: String {
        let value = cursorTimingAdvance
        guard abs(value) >= 0.000_5 else { return "0 ms" }
        return String(
            format: appLocalized(value > 0 ? "提前 %.0f ms" : "延后 %.0f ms"),
            abs(value) * 1_000
        )
    }

    private func adjustCursorTiming(by delta: TimeInterval) {
        var project = editorStore.project
        guard delta.isFinite, let sourceID = playheadSourceID, var media = project.source(sourceID)?.media,
              var reference = media.pointerEvents else { return }
        let advance = min(max(reference.sourceStartTime - reference.startOffset + delta, -1), 1)
        reference.sourceStartTime = max(advance, 0)
        reference.startOffset = max(-advance, 0)
        media.pointerEvents = reference
        project.setMedia(media, for: sourceID)
        performEditorCommand {
            try editorStore.replaceProject(with: project, actionName: "校准光标时间")
        }
    }

    @ViewBuilder
    var cameraInspector: some View {
        Group {
            if playheadSourceID.map({ mediaSession.inventories(for: $0).camera.hasVideo
                || (editorStore.project.source($0)?.capture.source == .cameraOnly && editorStore.project.timeline.insertedMedia(atOutputTime: playbackTime) == nil) }) == true {
                if case let .cameraMotion(id) = editorStore.selection {
                    CameraMotionTargetInspector(
                        editorStore: editorStore,
                        clipID: id,
                        onError: onError
                    )
                } else {
                    cameraInspectorControls
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(appLocalized("音画同步")).font(.appUI(size: 17, weight: .semibold))
                    if let sourceID = playheadSourceID {
                        Text(String(format: appLocalized("%@ · 播放头所在片段"), RecordingSourcePresentation.name(sourceID, in: editorStore.project)))
                            .font(.appUI(size: 12.5)).foregroundStyle(RecordingDesign.tertiary)
                        Text(String(format: appLocalized("%@没有摄像头，无需同步"), RecordingSourcePresentation.name(sourceID, in: editorStore.project)))
                            .font(.appUI(size: 13)).foregroundStyle(RecordingDesign.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(RecordingDesign.fill, in: RoundedRectangle(cornerRadius: 9))
                    } else {
                        Text(appLocalized("当前片段没有摄像头，无需同步")).font(.appUI(size: 13)).foregroundStyle(RecordingDesign.tertiary)
                    }
                }
            }
        }
    }

    /// Consult the displayed source and the same host resolution as export.
    /// A normally fullscreen presenter can have an editable inset at this frame.
    func cameraLayerScene(at time: TimeInterval) -> FrameScene? {
        let project = editorStore.previewProject
        guard let id = mediaSession.sourceID(at: time),
              let geometry = mediaSession.prepared?.recordingGeometry[id] else { return nil }
        let cameraOnly = project.source(id)?.capture.source == .cameraOnly
        guard let camera = geometry.cameraSize ?? (cameraOnly ? geometry.screenSize : nil) else { return nil }
        let aspect = EditorWorkspaceGeometry.aspectRatio(canvas: project.canvas, sourceSize: mediaSession.canvasSourceSize(for: project))
        return FrameSceneEvaluator.scene(project: project, time: time, outputDuration: mediaSession.outputDuration,
            canvasSize: .init(width: 1080 * aspect, height: 1080),
            sourceAspectRatio: geometry.screenSize.width / max(1, geometry.screenSize.height),
            cameraSourceSize: .init(width: camera.width, height: camera.height), cameraTimeline: mediaSession.mediaPlan?.camera, recordingSourceID: id)
    }

    var cameraInspectorControls: some View {
        let hasOverlay = editorStore.previewProject.timeline.videoClips.contains { $0.timing.contains(playbackTime) }
        let isInset = hasOverlay && cameraLayerScene(at: playbackTime)?.camera?.insetVideoID != nil
        let showsShape = isInset || !editorStore.sceneEditingPreviewProject.camera.isFullscreen
        return VStack(alignment: .leading, spacing: 14) {
            EditorToggle(
                isOn: Binding(
                    get: { !editorStore.sceneEditingPreviewProject.camera.isHidden },
                    set: { cameraBinding(\.isHidden, actionName: "切换摄像头显示").wrappedValue = !$0 }
                ),
                title: "显示摄像头"
            )

            if editorStore.sceneEditingPreviewProject.camera.isHidden {
                Button {
                    addCameraMotionAtPlayhead()
                } label: {
                    EditorSymbolLabel("在播放头添加出现动画", systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.editorQuiet)
            } else {
                EditorInspectorSection("位置与形状", icon: .shape) {
                    if !isInset {
                        EditorToggle(isOn: cameraBinding(\.isFullscreen, actionName: "全屏摄像头"), title: "全屏摄像头")
                    }
                    if showsShape {
                        EditorTransactionalPositionPad(
                            editorStore: editorStore,
                            title: "摄像头位置",
                            point: cameraBinding(
                                \.position,
                                actionName: "移动摄像头"
                            ),
                            commandScope: .camera,
                            actionName: "移动摄像头",
                            onError: onError
                        )

                        CameraShapeIconPicker(
                            selection: editorStore.sceneEditingPreviewProject.camera.shape,
                            onSelect: { cameraBinding(\.shape, actionName: "调整摄像头形状").wrappedValue = $0 }
                        )
                    }
                }

                EditorInspectorSection("外观", icon: .halfCircle) {
                    if showsShape {
                        EditorParameterGroup {
                            sliderRow(
                                "摄像头大小", label: "大小",
                                value: cameraBinding(\.size, actionName: "调整摄像头大小"),
                                resetValue: CameraStyle().size,
                                range: 0.05...0.8, format: .percent,
                                showsCanvasValue: true
                            )
                            if editorStore.sceneEditingPreviewProject.camera.shape != .circle {
                                sliderRow(
                                    "圆角程度", label: "圆角",
                                    value: cameraBinding(\.roundness, actionName: "调整摄像头圆角"),
                                    resetValue: CameraStyle().roundness,
                                    range: 0...1, format: .percent,
                                    showsCanvasValue: true
                                )
                            }
                            sliderRow(
                                "摄像头描边", label: "描边",
                                value: cameraBinding(\.borderWidth, actionName: "调整摄像头描边"),
                                resetValue: CameraStyle().borderWidth,
                                range: 0...18, format: .points,
                                showsCanvasValue: true
                            )
                            sliderRow(
                                "摄像头阴影", label: "阴影",
                                value: cameraBinding(\.shadowStrength, actionName: "调整摄像头阴影"),
                                resetValue: CameraStyle().shadowStrength,
                                range: 0...1, format: .percent,
                                showsCanvasValue: true
                            )
                        }
                    }
                    EditorToggle(
                        isOn: cameraBinding(\.isMirrored, actionName: "切换摄像头镜像"),
                        title: "镜像摄像头"
                    )
                }

                EditorInspectorSection("美颜", icon: .person) {
                    sliderRow("磨皮", value: cameraBinding(\.beauty.smoothing, actionName: "调整磨皮"),
                              resetValue: CameraStyle().beauty.smoothing,
                              range: 0...1, format: .percent)
                    sliderRow("美白", value: cameraBinding(\.beauty.whitening, actionName: "调整美白"),
                              resetValue: CameraStyle().beauty.whitening,
                              range: 0...1, format: .percent)
                }

                cameraLayoutAnimationSection

                EditorDisclosure("缩放联动", detail: EditorSliderValueFormat.multiplier.text(for: editorStore.sceneEditingPreviewProject.camera.scaleDuringZoom)) {
                    sliderRow("屏幕放大时的摄像头倍率",
                              value: cameraBinding(\.scaleDuringZoom, actionName: "调整摄像头缩放跟随"),
                              resetValue: CameraStyle().scaleDuringZoom,
                              range: 0.35...1.25, format: .multiplier)
                }

                EditorDisclosure(
                    "蒙版内取景",
                    detail: "\(EditorSliderValueFormat.multiplier.text(for: editorStore.sceneEditingPreviewProject.camera.contentScale)) · \(Int((editorStore.sceneEditingPreviewProject.camera.contentPosition.x * 100).rounded())), \(Int((editorStore.sceneEditingPreviewProject.camera.contentPosition.y * 100).rounded()))",
                    expanded: $isCameraMaskFramingExpanded
                ) {
                    let previewCamera = editorStore.sceneEditingPreviewProject.camera
                    let currentSourceID = mediaSession.sourceID(at: playbackTime)
                    let cameraSourceSize = currentSourceID
                        .flatMap { mediaSession.prepared?.recordingGeometry[$0] }
                        .flatMap { $0.cameraSize ?? (editorStore.previewProject.source(currentSourceID ?? RecordingSource.primaryID)?.capture.source == .cameraOnly ? $0.screenSize : nil) }
                    let sourceAspect = cameraSourceSize.map { Double($0.width / max($0.height, 1)) } ?? (16.0 / 9.0)
                    let isCameraOnly = currentSourceID.flatMap { editorStore.previewProject.source($0)?.capture.source == .cameraOnly } ?? false
                    let framingImage = playbackController.pausedCameraImage ?? (isCameraOnly ? playbackController.pausedScreenImage : nil)
                    let maskAspect: Double = switch previewCamera.shape {
                    case .square, .circle: 1.0
                    case .horizontal: 1.5
                    case .vertical: 0.72
                    case .original: sourceAspect
                    }
                    let maskCornerFraction: Double = switch previewCamera.shape {
                    case .circle: 0.5
                    default: 0.5 * previewCamera.roundness
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        EditorMaskFramingPad(
                            editorStore: editorStore,
                            previewImage: framingImage,
                            sourceAspectRatio: sourceAspect,
                            maskAspectRatio: maskAspect,
                            maskCornerFraction: maskCornerFraction,
                            isMirrored: previewCamera.isMirrored,
                            position: cameraBinding(
                                \.contentPosition,
                                actionName: "调整蒙版内取景"
                            ),
                            scale: cameraBinding(
                                \.contentScale,
                                actionName: "调整蒙版内素材缩放"
                            ),
                            scaleRange: 1...3,
                            commandScope: .camera,
                            positionActionName: "调整蒙版内取景",
                            scaleActionName: "调整蒙版内素材缩放",
                            onReset: {
                                var camera = editorStore.sceneEditingProject.camera
                                camera.contentPosition = NormalizedPoint(x: 0.5, y: 0.5)
                                camera.contentScale = 1
                                performEditorCommand {
                                    try editorStore.replaceCamera(
                                        with: camera,
                                        actionName: "重置蒙版内取景"
                                    )
                                }
                            },
                            onError: onError
                        )
                        sliderRow(
                            "蒙版内素材缩放",
                            value: cameraBinding(
                                \.contentScale,
                                actionName: "调整蒙版内素材缩放"
                            ),
                            resetValue: CameraStyle().contentScale,
                            range: 1...3,
                            format: .multiplier
                        )
                    }
                }

            }

            EditorDisclosure(
                "音画同步",
                detail: cameraSyncSummaryLabel,
                icon: cameraSyncIsUnmodified
                    ? "checkmark.circle.fill"
                    : "waveform.path.ecg",
                iconTint: cameraSyncIsUnmodified ? EditorTheme.secondaryText : EditorTheme.focus,
                expanded: $isCameraSyncEditing,
                accessibilityHint: isCameraSyncEditing ? "收起校正设置" : "展开校正设置"
            ) {
                cameraSyncCorrectionControls
                    .padding(.top, 6)
            }
        }
        .onAppear {
            if editorStore.isCameraMaskFramingActive {
                isCameraMaskFramingExpanded = true
            }
        }
        .onChange(of: editorStore.isCameraMaskFramingActive) { _, active in
            if active {
                isCameraMaskFramingExpanded = true
            }
        }
    }

    var cameraLayoutAnimationSection: some View {
        EditorInspectorSection("在播放头切换布局", icon: .layout) {
            HStack(spacing: 8) {
                cameraLayoutPresetButton("当前", icon: "viewfinder") {
                    addCameraMotionAtPlayhead()
                }
                cameraLayoutPresetButton("全屏", icon: "rectangle.fill") {
                    insertCameraLayoutPreset(
                        layout: .fullscreen,
                        position: NormalizedPoint(x: 0.5, y: 0.5),
                        size: 1
                    )
                }
                cameraLayoutPresetButton("画中画", icon: "rectangle.on.rectangle") {
                    insertCameraLayoutPreset(
                        layout: .shape(editorStore.sceneEditingProject.camera.shape),
                        position: editorStore.sceneEditingProject.camera.position,
                        size: editorStore.sceneEditingProject.camera.size
                    )
                }
                // EDT-063: saved layouts live in one compact menu on the same
                // row instead of a half-empty second row.
                EditorActionMenu(title: "我的摄像头布局预设", items:
                    savedLayoutPresets.map { preset in
                        .action(preset.name) { applySavedLayoutPreset(preset) }
                    }
                    + (savedLayoutPresets.isEmpty ? [] : [.separator])
                    + [.action(appLocalized("存为预设…")) {
                        layoutPresetName = ""
                        isNamingLayoutPreset = true
                    }]
                    + (savedLayoutPresets.isEmpty ? [] : [.separator] + savedLayoutPresets.map { preset in
                        .action(String(format: appLocalized("删除“%@”"), preset.name)) { deleteSavedLayoutPreset(preset) }
                    })
                ) {
                    EditorSymbol("ellipsis", size: 13)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(EditorTheme.secondaryText)
                        .frame(width: 28, height: 28)
                }
                .help(appLocalized("布局预设"))
                .accessibilityLabel("我的摄像头布局预设")
            }

            .onAppear { savedLayoutPresets = Self.loadSavedLayoutPresets() }
            .appDialog(isPresented: $isNamingLayoutPreset) {
                AppDialog(
                    title: "保存布局预设",
                    message: "记录摄像头与画面的构图，之后可在播放头位置复用。同名预设会被替换。",
                    symbol: "rectangle.3.group", input: layoutPresetName,
                    actions: [
                        .init(id: "cancel", title: "取消", role: .cancel),
                        .init(id: "save", title: "保存", role: .primary, requiresInput: true) { name in
                            layoutPresetName = name
                            saveCurrentLayoutAsPreset()
                        }
                    ]
                )
            }
        }
    }

    var cameraSyncOffset: TimeInterval {
        guard let sourceID = playheadSourceID, let camera = editorStore.project.source(sourceID)?.media.camera else { return 0 }
        let microphoneStart = editorStore.project.source(sourceID)?.media.microphone?.sourceStartTime ?? 0
        return camera.sourceStartTime - microphoneStart
    }

    var cameraSyncOffsetLabel: String {
        let milliseconds = Int((cameraSyncOffset * 1_000).rounded())
        return String(format: "%+d ms", milliseconds)
    }

    var cameraSyncIsUnmodified: Bool {
        abs(cameraSyncOffset) < 0.000_5 && cameraSyncAnchors.isEmpty
    }

    var cameraSyncSummaryLabel: String {
        if cameraSyncIsUnmodified { return appLocalized("同步正常") }
        if cameraSyncAnchors.isEmpty {
            return String(format: appLocalized("已应用 %@"), cameraSyncOffsetLabel)
        }
        return String(
            format: appLocalized("已应用 %@ · %lld 个分段点"),
            cameraSyncOffsetLabel, Int64(cameraSyncAnchors.count)
        )
    }

    var cameraSyncCorrectionControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sourceID = playheadSourceID {
                Text(String(format: appLocalized("%@ · 播放头所在片段"), RecordingSourcePresentation.name(sourceID, in: editorStore.project)))
                    .font(.appUI(size: 12.5)).foregroundStyle(RecordingDesign.tertiary)
            }
            HStack(spacing: 8) {
                Text(appLocalized("这份录制的偏移")).font(EditorTypography.controlLabel).foregroundStyle(EditorTheme.secondaryText)
                Spacer()
                Text(cameraSyncOffsetLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
                Button {
                    resetCameraSync()
                } label: {
                    EditorSymbolLabel("归零", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.editorGhost)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.compact, style: .continuous))
                .disabled(abs(cameraSyncOffset) < 0.000_5)
                .help(appLocalized("只归零这份录制的偏移，保留它的分段同步点"))
            }

            cameraSyncNudgeRow(
                stepTitle: "10 ms",
                onDelay: { adjustCameraSync(by: -0.010) },
                onAdvance: { adjustCameraSync(by: 0.010) }
            )
            cameraSyncNudgeRow(
                stepTitle: "1 帧",
                onDelay: { adjustCameraSync(by: -cameraSyncFrameDuration) },
                onAdvance: { adjustCameraSync(by: cameraSyncFrameDuration) }
            )

            Text("声音比画面先到时选提前")
                .font(EditorTypography.helper)
                .foregroundStyle(EditorTheme.tertiaryText)

            Divider().overlay(dividerColor)

            HStack(spacing: 8) {
                Text("分段同步点").font(EditorTypography.controlLabel).foregroundStyle(EditorTheme.secondaryText)
                Spacer()
                Text(String(
                    format: appLocalized("%lld 个 · 当前 %@"),
                    Int64(cameraSyncAnchors.count), cameraAnchorTotalOffsetLabel
                ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
            }

            if cameraAnchorSourceTime == nil {
                EditorSymbolLabel("当前播放头无法映射到源素材", systemImage: "exclamationmark.triangle")
                    .font(.appUI(size: 10))
                    .foregroundStyle(EditorTheme.secondaryText)
            } else if hasCameraAnchorAtPlayhead {
                cameraSyncNudgeRow(
                    stepTitle: "10 ms",
                    onDelay: { adjustCameraAnchor(by: -0.010) },
                    onAdvance: { adjustCameraAnchor(by: 0.010) }
                )

                Button("删除播放头同步点", role: .destructive) {
                    removeCameraAnchorAtPlayhead()
                }
                .buttonStyle(.editorDestructive)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                Button {
                    adjustCameraAnchor(by: 0)
                } label: {
                    EditorSymbolLabel("在播放头固定同步点", systemImage: "mappin.and.ellipse")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.editorQuiet)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            }

            Text("在错位开始前固定一个点，再到错位处调整")
                .font(EditorTypography.helper)
                .foregroundStyle(EditorTheme.tertiaryText)
        }
    }

    func cameraSyncNudgeRow(
        stepTitle: String,
        onDelay: @escaping () -> Void,
        onAdvance: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(appLocalized(stepTitle))
                .font(.appUI(size: 11).monospacedDigit())
                .foregroundStyle(EditorTheme.secondaryText)
                .fixedSize()
                .frame(minWidth: 36, alignment: .leading)
            // Same order as the cursor's timing: earlier on the left.
            Button(action: onAdvance) {
                Text(appLocalized("提前")).frame(maxWidth: .infinity)
            }
            .accessibilityLabel(String(format: appLocalized("画面提前 %@"), appLocalized(stepTitle)))
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
            Button(action: onDelay) {
                Text(appLocalized("延后")).frame(maxWidth: .infinity)
            }
            .accessibilityLabel(String(format: appLocalized("画面延后 %@"), appLocalized(stepTitle)))
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        }
        .buttonStyle(.editorQuiet)
    }

    var cameraSyncFrameDuration: TimeInterval {
        1 / max(playheadSourceID.map { mediaSession.inventories(for: $0).camera.videoFrameRate ?? 25 } ?? 25, 1)
    }

    var cameraSyncAnchors: [MediaSyncAnchor] {
        playheadSourceID.flatMap { editorStore.project.source($0)?.media.camera?.syncAnchors } ?? []
    }

    var cameraAnchorSourceTime: TimeInterval? {
        playheadSourcePosition?.time
    }

    var cameraAnchorOffset: TimeInterval {
        guard let sourceTime = cameraAnchorSourceTime else { return 0 }
        return MediaSyncAnchorCurve(cameraSyncAnchors).offset(atSourceTime: sourceTime)
    }

    var cameraAnchorTotalOffsetLabel: String {
        let milliseconds = Int(((cameraSyncOffset + cameraAnchorOffset) * 1_000).rounded())
        return String(format: "%+d ms", milliseconds)
    }

    var cameraAnchorTolerance: TimeInterval {
        max(cameraSyncFrameDuration / 2, 0.020)
    }

    var hasCameraAnchorAtPlayhead: Bool {
        guard let sourceTime = cameraAnchorSourceTime else { return false }
        return cameraSyncAnchors.contains {
            abs($0.sourceTime - sourceTime) <= cameraAnchorTolerance
        }
    }

    /// Positive delta advances the visible camera by sampling a later source
    /// frame at the same output time. Negative delta delays it. Editing the
    /// persisted source trim means preview and export consume one identical
    /// mapping rather than applying a player-only correction.
    func adjustCameraSync(by delta: TimeInterval) {
        var project = editorStore.project
        guard let sourceID = playheadSourceID, var media = project.source(sourceID)?.media, var camera = media.camera else { return }
        camera.sourceStartTime = max(camera.sourceStartTime + delta, 0)
        media.camera = camera
        project.setMedia(media, for: sourceID)
        commitCameraSyncProject(
            project,
            actionName: "校准摄像头音画同步",
            auditionAt: playbackTime
        )
    }

    func resetCameraSync() {
        var project = editorStore.project
        guard let sourceID = playheadSourceID, var media = project.source(sourceID)?.media,
              var camera = media.camera else { return }
        camera.sourceStartTime = media.microphone?.sourceStartTime ?? 0
        media.camera = camera
        project.setMedia(media, for: sourceID)
        commitCameraSyncProject(
            project,
            actionName: "归零摄像头音画同步",
            auditionAt: playbackTime
        )
    }

    func adjustCameraAnchor(by delta: TimeInterval) {
        guard let sourceTime = cameraAnchorSourceTime else { return }
        var project = editorStore.project
        guard let sourceID = playheadSourceID, var media = project.source(sourceID)?.media, var camera = media.camera else { return }
        let curve = MediaSyncAnchorCurve(camera.syncAnchors)
        if let index = camera.syncAnchors.indices.min(by: {
            abs(camera.syncAnchors[$0].sourceTime - sourceTime)
                < abs(camera.syncAnchors[$1].sourceTime - sourceTime)
        }), abs(camera.syncAnchors[index].sourceTime - sourceTime) <= cameraAnchorTolerance {
            camera.syncAnchors[index].offset = min(
                max(camera.syncAnchors[index].offset + delta, -10),
                10
            )
        } else {
            camera.syncAnchors.append(MediaSyncAnchor(
                sourceTime: sourceTime,
                offset: curve.offset(atSourceTime: sourceTime) + delta
            ))
        }
        media.camera = camera
        project.setMedia(media, for: sourceID)
        commitCameraSyncProject(
            project,
            actionName: "调整摄像头分段同步",
            auditionAt: playbackTime
        )
    }

    func removeCameraAnchorAtPlayhead() {
        guard let sourceTime = cameraAnchorSourceTime else { return }
        var project = editorStore.project
        guard let sourceID = playheadSourceID, var media = project.source(sourceID)?.media, var camera = media.camera,
              let index = camera.syncAnchors.indices.min(by: {
                  abs(camera.syncAnchors[$0].sourceTime - sourceTime)
                      < abs(camera.syncAnchors[$1].sourceTime - sourceTime)
              }), abs(camera.syncAnchors[index].sourceTime - sourceTime) <= cameraAnchorTolerance
        else { return }
        camera.syncAnchors.remove(at: index)
        media.camera = camera
        project.setMedia(media, for: sourceID)
        commitCameraSyncProject(
            project,
            actionName: "删除摄像头同步点",
            auditionAt: playbackTime
        )
    }

    func commitCameraSyncProject(
        _ project: RecorderProject,
        actionName: String,
        auditionAt outputTime: TimeInterval
    ) {
        do {
            try editorStore.replaceProject(with: project, actionName: actionName)
            playbackController.scheduleCameraSyncAudition(at: outputTime)
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Read the programme inventory even when the playhead is over a silent insert.
    /// The compact footer only exposes channels that can be adjusted.
    func programmeAudioRows(showsMissing: Bool = false) -> some View {
        EditorParameterGroup {
            if projectHasSystemAudio {
                audioVolumeRow(
                    "系统声音", icon: .speaker, detail: "录屏中的应用与系统声音",
                    value: audioBinding(\.systemVolume, actionName: "调整系统声音音量"),
                    resetValue: AudioStyle().systemVolume,
                    isMuted: audioBinding(\.isSystemMuted, actionName: "切换系统声音"),
                    accessibilityStem: "editor.audio.system"
                )
            } else if showsMissing {
                audioGhostStrip("系统声音", icon: .speaker)
            }
            if projectHasMicrophoneAudio {
                audioVolumeRow(
                    "麦克风", icon: .microphone, detail: "独立录制的人声轨道",
                    value: audioBinding(\.microphoneVolume, actionName: "调整麦克风音量"),
                    resetValue: AudioStyle().microphoneVolume,
                    isMuted: audioBinding(\.isMicrophoneMuted, actionName: "切换麦克风"),
                    accessibilityStem: "editor.audio.microphone"
                )
            } else if showsMissing {
                audioGhostStrip("麦克风", icon: .microphone)
            }
            if projectHasSystemAudio || projectHasMicrophoneAudio {
                Divider().padding(.vertical, 5)
            }
            interactionSoundControls
            Divider().padding(.vertical, 5)
            EditorToggle(isOn: audioBinding(\.matchExportLoudness, actionName: "统一导出响度"), title: "统一导出响度")
                .accessibilityIdentifier("editor.audio.matchLoudness")
            if editorStore.previewProject.audio.matchExportLoudness {
                Text(appLocalized("按整段混音调整至约 −16 LUFS，保留峰值余量。"))
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var keyboardSummary: String {
        guard hasKeyboardActivity else { return appLocalized(recordsKeyboardHints ? "下次记录" : "未记录") }
        return appLocalized(editorStore.previewProject.timeline.showsKeyboardHints == true ? "已显示" : "已隐藏")
    }

    var keyboardHintControls: some View {
        EditorParameterGroup {
            if hasKeyboardActivity {
                if let id = editorStore.selectedKeyboardID,
                   let clip = mediaSession.mediaPlan?.pointer
                    .keyboardClips(edits: editorStore.project.timeline.keyboardEdits).first(where: { $0.id == id }) {
                    KeyboardHintClipActions(clip: clip) { action in
                        do { try editorStore.editKeyboardClip(clip, action: action) }
                        catch { onError(appErrorDescription(error)) }
                    }
                    Divider().padding(.vertical, 3)
                }
                EditorToggle(isOn: Binding(
                    get: { editorStore.previewProject.timeline.showsKeyboardHints == true },
                    set: { show in
                        commitTimelineEdit(editorStore, action: "切换键盘提示") { $0.showsKeyboardHints = show }
                    }
                ), title: "显示键盘提示（全片）")
                .accessibilityIdentifier("editor.cursor.keyboardHints")
                if editorStore.previewProject.timeline.showsKeyboardHints == true {
                    sliderRow("提示大小", value: editorKeyboardHintBinding(store: editorStore, keyPath: \.scale,
                        actionName: "调整按键提示大小", onError: onError), resetValue: 1,
                        range: KeyboardHintStyle.scaleRange, interactionScope: .project, format: .percent)
                        .accessibilityIdentifier("editor.keyboard.scale")
                    sliderRow("背景不透明度", value: editorKeyboardHintBinding(store: editorStore, keyPath: \.backgroundOpacity,
                        actionName: "调整按键背景不透明度", onError: onError), resetValue: KeyboardHintStyle.defaultBackgroundOpacity,
                        range: KeyboardHintStyle.opacityRange, interactionScope: .project, format: .percent)
                        .accessibilityIdentifier("editor.keyboard.backgroundOpacity")
                    sliderRow("整体不透明度", value: editorKeyboardHintBinding(store: editorStore, keyPath: \.opacity,
                        actionName: "调整按键提示不透明度", onError: onError), resetValue: 1,
                        range: KeyboardHintStyle.opacityRange, interactionScope: .project, format: .percent)
                        .accessibilityIdentifier("editor.keyboard.opacity")
                }
                EditorToggle(isOn: Binding(get: { editorStore.showsKeyboardTrack },
                                           set: { editorStore.showsKeyboardTrack = $0 }), title: "展开按键轨道")
                    .accessibilityIdentifier("editor.keyboard.track")
                    .help(appLocalized("选中提示后可拖动两端，或用 Q、W 修剪，S 分割，D 删除。"))
                Divider().padding(.vertical, 3)
            } else if let prepared = mediaSession.prepared {
                let trimmed = prepared.payload.sourceTracks.recordedKeyboardActivity
                Text(appLocalized(trimmed ? "原片有键盘标记，当前剪辑没有保留输入片段。调整裁剪范围后可显示提示。"
                                          : "这段录屏没有按键记录，无法生成按键提示和打字声。录制时键盘图标变蓝表示已记录。"))
                    .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("editor.cursor.keyboardUnavailable")
            }
            EditorToggle(isOn: $recordsKeyboardHints, title: "下次录制时记录按键")
                .accessibilityIdentifier("editor.keyboard.recordNext")
            Text(appLocalized("只记录常用快捷键和可编辑区域的敲击时间。不保存文字，跳过安全输入。"))
                .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hasKeyboardActivity: Bool {
        mediaSession.mediaPlan?.pointer.hasKeyboardActivity(edits: editorStore.project.timeline.keyboardEdits) == true
    }

    private var interactionSoundControls: some View {
        EditorInteractionSoundControls(
            editorStore: editorStore, playbackController: playbackController,
            missingClicks: mediaSession.mediaPlan?.pointer.segments.contains { $0.firstClickTime != nil } == false,
            missingTyping: mediaSession.mediaPlan?.pointer.keyboardMarkers.contains { $0.activity == .typing } == false,
            onError: onError
        )
    }

    var audioInspector: some View {
        VStack(alignment: .leading, spacing: usesCompactSelectedAudioLayout ? 8 : 14) {
            if let segmentID = selectedPrimarySegmentForAudio {
                selectedAudioContext(segmentID)
                EditorInspectorSection("片段声音", icon: .waveform, showsTitle: !usesCompactSelectedAudioLayout) {
                    VStack(alignment: .leading, spacing: 4) {
                    if editorStore.previewProject.timeline.primarySegmentAudioOverrides[segmentID]?.videoAudio?.detachedGroup != nil {
                        Text(appLocalized("声音已分离到音频轨")).foregroundStyle(EditorTheme.secondaryText)
                    } else if let context = primarySegmentContext(id: segmentID), context.segment.media != nil {
                        if insertedSegmentHasControllableSound(context.segment) {
                            insertedSegmentSoundRows(segmentID: segmentID, segment: context.segment)
                        } else {
                            audioGhostStrip(
                                "片段声音",
                                icon: .speakerOff
                            )
                        }
                    } else {
                    if sourceHasAudio {
                        audioVolumeRow(
                            "系统声音",
                            icon: .speaker,
                            detail: segmentAudioSourceDetail(segmentID, microphone: false),
                            value: primarySegmentSystemVolumeBinding(
                                segmentID: segmentID
                            ),
                            resetValue: editorStore.project.audio.systemVolume,
                            isMuted: primarySegmentSystemMuteBinding(
                                segmentID: segmentID
                            ),
                            commandScope: .selection,
                            accessibilityStem: "editor.audio.segment.system"
                        )
                    }
                    if microphoneHasAudio {
                        audioVolumeRow(
                            "麦克风",
                            icon: .microphone,
                            detail: segmentAudioSourceDetail(segmentID, microphone: true),
                            value: primarySegmentMicrophoneVolumeBinding(
                                segmentID: segmentID
                            ),
                            resetValue: editorStore.project.audio.microphoneVolume,
                            isMuted: primarySegmentMicrophoneMuteBinding(
                                segmentID: segmentID
                            ),
                            commandScope: .selection,
                            accessibilityStem: "editor.audio.segment.microphone"
                        )
                    }
                    }
                    }
                }
            } else {
                EditorInspectorSection("音量", icon: .speaker) {
                    programmeAudioRows()
                }
            }
            if let segmentID = selectedPrimarySegmentForAudio {
                // The clip's own edits (split, merge, restore, delete) sit with
                // its sound, so selecting a clip never hides what can be done
                // with it behind another tab.
                primarySegmentInspector(id: segmentID)
            }
        }
    }

    /// A silent placeholder where a channel would sit, so the page shows
    /// what the recording did not capture.
    func audioGhostStrip(
        _ title: String,
        icon: AppLineIcon.Kind
    ) -> some View {
        EditorMixerGhostStrip(title: title, icon: icon)
    }

    private var selectedPrimarySegmentForAudio: UUID? {
        guard case let .primarySegment(id) = editorStore.selection else { return nil }
        return id
    }

    func primarySegmentSystemVolumeBinding(segmentID: UUID) -> Binding<Double> {
        editorPrimarySegmentAudioBinding(
            store: editorStore,
            segmentID: segmentID,
            get: { project, overrides in
                overrides.systemVolume
                    ?? project.audio.systemVolume
            },
            set: { overrides, value in
                overrides.systemVolume = min(max(value, 0), 1)
            },
            actionName: "调整当前片段系统声音",
            onError: onError
        )
    }

    func primarySegmentSystemMuteBinding(segmentID: UUID) -> Binding<Bool> {
        editorPrimarySegmentAudioBinding(
            store: editorStore,
            segmentID: segmentID,
            get: { project, overrides in
                overrides.isSystemMuted ?? project.audio.isSystemMuted
            },
            set: { $0.isSystemMuted = $1 },
            actionName: "切换当前片段系统声音",
            onError: onError
        )
    }

    func primarySegmentMicrophoneVolumeBinding(
        segmentID: UUID
    ) -> Binding<Double> {
        editorPrimarySegmentAudioBinding(
            store: editorStore,
            segmentID: segmentID,
            get: { project, overrides in
                overrides.microphoneVolume
                    ?? project.audio.microphoneVolume
            },
            set: { overrides, value in
                overrides.microphoneVolume = min(max(value, 0), 1)
            },
            actionName: "调整当前片段麦克风",
            onError: onError
        )
    }

    func primarySegmentMicrophoneMuteBinding(
        segmentID: UUID
    ) -> Binding<Bool> {
        editorPrimarySegmentAudioBinding(
            store: editorStore,
            segmentID: segmentID,
            get: { project, overrides in
                overrides.isMicrophoneMuted ?? project.audio.isMicrophoneMuted
            },
            set: { $0.isMicrophoneMuted = $1 },
            actionName: "切换当前片段麦克风",
            onError: onError
        )
    }

    func audioVolumeRow(
        _ title: String,
        icon: AppLineIcon.Kind,
        detail: String,
        value: Binding<Double>,
        resetValue: Double,
        isMuted: Binding<Bool>,
        commandScope: EditorInteractionCommandScope = .audio,
        accessibilityStem: String
    ) -> some View {
        EditorMixerStrip(
            editorStore: editorStore,
            title: title,
            icon: icon,
            detail: detail,
            volume: value,
            resetValue: resetValue,
            isMuted: isMuted,
            commandScope: commandScope,
            accessibilityStem: accessibilityStem,
            onError: onError
        )
    }

    func sliderRow(
        _ title: String,
        label: String? = nil,
        value: Binding<Double>,
        resetValue: Double,
        range: ClosedRange<Double>,
        interactionScope: EditorInteractionCommandScope? = nil,
        format: EditorSliderValueFormat = .decimal2,
        showsCanvasValue: Bool = false
    ) -> some View {
        EditorTransactionalSliderRow(
            editorStore: editorStore,
            title: label ?? title,
            value: value,
            range: range,
            resetValue: resetValue,
            commandScope: interactionScope ?? inferredContinuousCommandScope,
            format: format,
            accessibilityTitle: title,
            showsCanvasValue: showsCanvasValue,
            onError: onError
        )
    }

    var inferredContinuousCommandScope: EditorInteractionCommandScope {
        switch selectedInspector {
        case .frame: return .canvas
        case .opening: return .project
        case .camera: return .camera
        case .audio: return .audio
        case .cursor: return .cursor
        case .zoom: return .selection
        }
    }

    func canvasBinding<Value>(
        _ keyPath: WritableKeyPath<CanvasStyle, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorCanvasBinding(
            store: editorStore, keyPath: keyPath,
            actionName: actionName, onError: onError
        )
    }

    func cameraBinding<Value>(
        _ keyPath: WritableKeyPath<CameraStyle, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorCameraBinding(
            store: editorStore, keyPath: keyPath,
            actionName: actionName, onError: onError
        )
    }

    func audioBinding<Value>(
        _ keyPath: WritableKeyPath<AudioStyle, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorAudioBinding(
            store: editorStore, keyPath: keyPath,
            actionName: actionName, onError: onError
        )
    }

    func cursorBinding<Value>(
        _ keyPath: WritableKeyPath<CursorStyle, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorCursorBinding(
            store: editorStore, keyPath: keyPath,
            actionName: actionName, onError: onError
        )
    }

    func motionBinding<Value>(
        _ keyPath: WritableKeyPath<MotionStyle, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorMotionBinding(
            store: editorStore, keyPath: keyPath,
            actionName: actionName, onError: onError
        )
    }

}

/// Measure the ink rather than the image canvas. Both the grid and the live
/// sample keep the native aspect ratio and the asset's original click point.
struct CursorArtwork {
    let size: CGSize
    let offset: CGSize
    let tip: UnitPoint

    init(asset: ResolvedCursorAsset, extent: CGFloat) {
        let rect = CursorAssetLibrary.previewBounds[asset.id] ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let natural = asset.metrics.intrinsicSize
        let scale = extent / max(1, max(natural.width * rect.width, natural.height * rect.height))
        size = CGSize(width: natural.width * scale, height: natural.height * scale)
        offset = CGSize(width: size.width * (0.5 - rect.midX), height: size.height * (0.5 - rect.midY))
        tip = UnitPoint(x: asset.metrics.hotspot.x, y: asset.metrics.hotspot.y)
    }

    var clickPoint: CGSize {
        CGSize(width: offset.width + (tip.x - 0.5) * size.width,
               height: offset.height + (tip.y - 0.5) * size.height)
    }
}

struct CursorStyleGrid: View {
    let assets: [ResolvedCursorAsset]
    @Binding var selection: CursorAssetID

    @State private var lastArrow: CursorAssetID = .roundedArrow

    var body: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 5), spacing: 6) {
                ForEach(assets) { asset in
                    let arrow = selection.isRoundedArrow ? selection : lastArrow
                    let variant = asset.id == .roundedArrow ? arrow : asset.id
                    let selected = selection == variant || (selection == .systemArrow && asset.id == .automatic)
                    CursorOptionTile(title: asset.displayName, selected: selected,
                                     isStyle: true, action: { selection = variant }) {
                        if let choice = CursorAssetLibrary.resolvedAsset(for: variant), let image = choice.image {
                            Color.clear.overlay {
                                let art = CursorArtwork(asset: choice, extent: 29)
                                Image(nsImage: image).resizable().interpolation(.high)
                                    .frame(width: art.size.width, height: art.size.height)
                                    .offset(art.offset)
                            }
                        }
                    }
                    .accessibilityIdentifier("editor.cursor." + asset.id.rawValue)
                }
            }
            if selection.isRoundedArrow {
                HStack(spacing: 10) {
                    Text(appLocalized("箭头颜色")).font(EditorTypography.controlLabel)
                        .foregroundStyle(EditorTheme.secondaryText)
                    Spacer()
                    ForEach([CursorAssetID.roundedArrow, .roundedArrowWhite]) { id in
                        let white = id == .roundedArrowWhite
                        let selected = selection == id
                        let label = appLocalized(white ? "白色" : "黑色")
                        Button { selection = id } label: {
                            Circle().fill(white ? Color.white : Color(red: 0.043, green: 0.078, blue: 0.141))
                                .overlay { Circle().strokeBorder(Color.gray.opacity(0.33), lineWidth: 1) }
                                .frame(width: 20, height: 20)
                                .overlay {
                                    if selected {
                                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(white ? Color.black : Color.white)
                                    }
                                }
                                .padding(3)
                                .overlay { Circle().strokeBorder(selected ? EditorTheme.focus : .clear, lineWidth: 1.5) }
                                .frame(width: 28, height: 30).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .appButtonKeyboardFocus(in: Circle())
                        .accessibilityLabel(label).accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("editor.cursor.tint." + id.rawValue)
                        .help(label)
                    }
                }
                .transition(.editorSwap(edge: .top))
            }
        }
        .animation(SpringMotion.settle, value: selection.isRoundedArrow)
        .onChange(of: selection, initial: true) { _, id in
            if id.isRoundedArrow { lastArrow = id }
        }
    }
}

private struct CursorOptionTile<Glyph: View>: View {
    let title: String
    let selected: Bool
    let isStyle: Bool
    let action: () -> Void
    @ViewBuilder let glyph: () -> Glyph

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        Button(action: action) {
            Color.clear
                .frame(height: isStyle ? 62 : 55)
                .overlay {
                    VStack(spacing: 1) {
                        glyph().frame(maxWidth: .infinity, maxHeight: .infinity)
                        Text(appLocalized(title)).font(.appUI(size: 11, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.76)
                            .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.secondaryText)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 3)
                }
                .background(selected ? EditorTheme.selectionWash : EditorTheme.chrome(0.035), in: shape)
                .overlay { shape.strokeBorder(selected ? EditorTheme.selectionTint : .clear, lineWidth: 1.25) }
                .contentShape(shape)
                .animation(SpringMotion.wash, value: selected)
        }
        .buttonStyle(.editorThumbnail)
        .appButtonKeyboardFocus(in: shape)
        .accessibilityLabel(appLocalized(title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(appLocalized(title))
    }
}

struct CursorClickEffectStylePicker: View {
    let selection: CursorClickEffectStyle
    let color: Color
    let onSelect: (CursorClickEffectStyle) -> Void
    @State private var hoveredStyle: CursorClickEffectStyle?

    private func shortName(for style: CursorClickEffectStyle) -> String {
        switch style {
        case .ripple: return "涟漪"
        case .glow: return "光晕"
        case .pulse: return "双环"
        case .burst: return "微闪"
        case .none: return "无"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(CursorClickEffectStyle.allCases, id: \.self) { style in
                CursorOptionTile(title: shortName(for: style), selected: selection == style,
                                 isStyle: false, action: { onSelect(style) }) {
                    CursorClickEffectPreviewGlyph(style: style, isActive: hoveredStyle == style, color: color)
                }
                .onHover { inside in
                    if inside { hoveredStyle = style } else if hoveredStyle == style { hoveredStyle = nil }
                }
                .help(appLocalized(style.displayName))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// The tile and the replay use the same geometry as a click in the video.
/// Only the hovered tile runs, once from the beginning of the gesture.
struct CursorClickEffectPreviewGlyph: View {
    let style: CursorClickEffectStyle
    let isActive: Bool
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.editorIsActive) private var editorActive
    @State private var start: Date?

    var body: some View {
        let runs = isActive && editorActive && !reduceMotion && style != .none
        TimelineView(.animation(minimumInterval: 1 / 60, paused: start == nil || !runs)) { timeline in
            if style == .none {
                EditorSymbol("slash.circle", size: 18).foregroundStyle(EditorTheme.secondaryText)
            } else {
                let progress = start.map { timeline.date.timeIntervalSince($0) / 0.55 } ?? 0.25
                glyph(phase: progress)
            }
        }
        .frame(width: 28, height: 24)
        .task(id: runs) {
            guard runs else { start = nil; return }
            start = Date()
            try? await Task.sleep(for: .milliseconds(560))
            if !Task.isCancelled { start = nil }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    func glyph(phase: Double, height: Double = 16, opacity: Double = 1) -> some View {
        if let g = CursorRenderGeometry.clickGeometry(style: style, progress: phase, baseHeight: height,
                                                        opacityMultiplier: opacity) {
            ZStack {
                part(g.primaryDiameter, g.primaryLineWidth, g.primaryIsFilled, g.primaryGlowRadius, g.primaryOpacity)
                part(g.secondaryDiameter, g.secondaryLineWidth, g.secondaryIsFilled, g.secondaryGlowRadius, g.secondaryOpacity)
                if g.accentSize > 0 {
                    ForEach(0..<4) { i in
                        Circle().fill(color.opacity(g.accentOpacity)).frame(width: g.accentSize, height: g.accentSize)
                            .offset(y: g.accentOffset).rotationEffect(.degrees(Double(i) * 90))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func part(_ size: CGFloat, _ line: CGFloat, _ filled: Bool, _ glow: CGFloat, _ opacity: Double) -> some View {
        if size > 0 {
            Circle().fill(filled ? color : .clear)
                .overlay { Circle().stroke(color, lineWidth: line) }
                .frame(width: size, height: size)
                .shadow(color: color.opacity(0.6), radius: glow).opacity(opacity)
        }
    }
}

/// 点击颜色选择器：包含跟随光标主题色快捷选项、高频预设色板与自定义拾色器。
struct CursorClickColorPicker: View {
    let editorStore: EditorStore
    let selectedColor: HexColor?
    let defaultColor: HexColor
    let onError: (String) -> Void
    let onSelect: (HexColor?) -> Void

    private static let presets: [(name: String, hex: HexColor)] = [
        ("紫色", HexColor(rgb24: 0x7C_5C_FC)),
        ("蓝色", HexColor(rgb24: 0x38_BD_F8)),
        ("绿色", HexColor(rgb24: 0x10_B9_81)),
        ("橙色", HexColor(rgb24: 0xF9_73_16)),
        ("粉色", HexColor(rgb24: 0xEC_48_99)),
        ("白色", HexColor(rgb24: 0xFF_FF_FF)),
    ]

    @State private var showsCustomColor = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("颜色").font(EditorTypography.controlLabel).foregroundStyle(EditorTheme.primaryText).fixedSize()
                Spacer(minLength: 0)
                Button { onSelect(nil) } label: {
                    AppLineIcon(kind: .undo, size: 13)
                        .foregroundStyle(EditorTheme.chrome(selectedColor == nil ? 0.32 : 0.62))
                        .frame(width: 25, height: 28)
                }
                .buttonStyle(.editorToolbarPress).help("恢复光标默认颜色")
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel(appLocalized("点击颜色：跟随光标主题"))
            }
            HStack(spacing: 8) {
                ForEach(Self.presets, id: \.hex) { preset in
                    let isSelected = selectedColor == preset.hex
                    Button { onSelect(preset.hex) } label: {
                        // A hairline keeps light swatches visible on paper;
                        // the selection ring stands off by a hair of island.
                        Circle().fill(Color(hex: preset.hex))
                            .overlay(Circle().strokeBorder(EditorTheme.chrome(0.12), lineWidth: 0.5))
                            .frame(width: 18, height: 18)
                            .padding(3.5)
                            .overlay(Circle().strokeBorder(EditorTheme.selectionTint.opacity(isSelected ? 0.95 : 0), lineWidth: 1.5))
                            .animation(SpringMotion.snappy, value: isSelected)
                    }
                    .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 10, cornerStyle: .circular)).help(appLocalized(preset.name))
                    .appButtonKeyboardFocus(in: Circle())
                    .accessibilityLabel(String(format: appLocalized("预设颜色：%@"), appLocalized(preset.name)))
                    .accessibilityAddTraits(selectedColor == preset.hex ? .isSelected : [])
                }
                Button { showsCustomColor = true } label: {
                    let custom = selectedColor.flatMap { hex in Self.presets.contains { $0.hex == hex } ? nil : hex }
                    Circle()
                        .fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                        .overlay {
                            Circle().fill(custom.map { Color(hex: $0) } ?? EditorTheme.panelRaised).padding(custom == nil ? 4 : 3)
                        }
                        .overlay {
                            if custom == nil {
                                EditorSymbol("plus", size: 10.5).font(.appUI(size: 10, weight: .bold)).foregroundStyle(EditorTheme.chrome(0.6))
                            }
                        }
                        .frame(width: 20, height: 20)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 10, cornerStyle: .circular)).accessibilityLabel(appLocalized("自定义点击颜色"))
                .appButtonKeyboardFocus(in: Circle())
                .editorPopoverKeyboardEntry { showsCustomColor = true }
                .editorPopover(isPresented: $showsCustomColor, establishesKeyboardEntry: false) {
                    EditorTransactionalColorInput(editorStore: editorStore, title: "点击颜色",
                        value: customColorBinding, commandScope: .cursor,
                        actionName: "调整点击动画颜色", onError: onError, presentsPalette: true)
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var customColorBinding: Binding<HexColor> {
        let optional = editorCursorBinding(
            store: editorStore,
            keyPath: \.clickColor,
            actionName: "调整点击动画颜色",
            onError: onError
        )
        return Binding(
            get: { optional.wrappedValue ?? defaultColor },
            set: { optional.wrappedValue = $0 }
        )
    }
}

/// An illustrative preview responds to an explicit replay or a setting change;
/// it never runs a perpetual animation just because this page is selected.
private struct EditorCursorStylePreview: View {
    let style: CursorStyle
    let motion: MotionStyle
    @State private var replayID = 0
    @State private var started: Date?
    @Environment(\.editorIsActive) private var isEditorActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sampleHeight: CGFloat = 100
    private static let click = 0.72
    private static let demo = PointerTrack((0...36).map { index in
        let t = Double(index) / 36
        let u = t * t * t * (10 + t * (6 * t - 15))
        return PointerEventRecord(time: click * t,
            location: .init(x: 0.14 + 0.36 * u, y: 0.62 - 0.12 * u - 0.15 * u * (1 - u)),
            kind: index == 36 ? .leftClick : .move)
    })

    @ViewBuilder private func pointer(_ asset: ResolvedCursorAsset, at time: Double, width: CGFloat) -> some View {
        // Idle hiding belongs to the footage. Leave the chosen shape visible
        // when the demo stops, even for a very short idle delay.
        let sample = Self.demo.evaluation(at: min(time, Self.click + 1), motion: motion, style: demoStyle).cursor
        if let image = asset.image, let sample {
            let extent = min(48, max(22, 29 * style.size))
            let art = CursorArtwork(asset: asset, extent: extent)
            // Reserve the full ripple around the hotspot, including for arrows
            // with a tip near the top. Keep that landing point stable during the click.
            let clickHeight = min(38, extent * 0.65 * style.clickScale)
            let limit = Self.sampleHeight / 2 - 3 - clickHeight
            let tipY = art.clickPoint.height
            let shift = style.clickEffectStyle == .none ? 0 : min(limit, max(-limit, tipY)) - tipY
            let travel = CGSize(width: (sample.location.x - 0.5) * min(width, 280),
                                height: (sample.location.y - 0.5) * 80 + shift)
            ZStack {
                if let phase = sample.clickPhase {
                    CursorClickEffectPreviewGlyph(style: style.clickEffectStyle, isActive: false,
                        color: Color(hex: style.clickColor ?? asset.metrics.clickColor))
                        .glyph(phase: phase.progress, height: clickHeight, opacity: style.clickOpacity)
                        .offset(art.clickPoint)
                }
                Image(nsImage: image).resizable().interpolation(.high)
                    .frame(width: art.size.width, height: art.size.height)
                    .scaleEffect(sample.pressScale, anchor: art.tip)
                    .rotationEffect(.radians(-sample.rotationRadians), anchor: art.tip)
                    .offset(art.offset)
            }
            .offset(travel)
        }
    }

    private var demoStyle: CursorStyle {
        var copy = style
        copy.hideWhenIdle = false
        return copy
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let asset = CursorAssetLibrary.resolvedAsset(for: style.assetID)
        return Button { replayID += 1 } label: {
            ZStack {
                LinearGradient(colors: [EditorTheme.selectionWash, EditorTheme.focus.opacity(0.025)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if let asset {
                    GeometryReader { geometry in
                        TimelineView(.animation(paused: started == nil || !isEditorActive || reduceMotion)) { timeline in
                            let time = started.map { max(0, timeline.date.timeIntervalSince($0)) } ?? 1.75
                            pointer(asset, at: time, width: geometry.size.width)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                    }
                }
            }
            .frame(height: Self.sampleHeight)
            .overlay(alignment: .bottomTrailing) {
                AppLineIcon(kind: .refresh, size: 15)
                    .foregroundStyle(EditorTheme.focus)
                    .frame(width: 26, height: 26)
                    .background(EditorTheme.panelSurface, in: Circle())
                    .padding(8)
            }
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .appButtonKeyboardFocus(in: shape)
        .accessibilityLabel(appLocalized("播放光标效果示意"))
        .accessibilityValue(appLocalized(asset?.displayName ?? "系统"))
        .accessibilityIdentifier("editor.cursor.preview")
        .help(appLocalized("点击重播"))
        .task(id: "\(replayID):\(style.assetID):\(style.clickEffectStyle):\(style.pressesOnClick):\(motion.cursor):\(isEditorActive):\(reduceMotion)") {
            guard isEditorActive else { started = nil; return }
            started = reduceMotion ? Date().addingTimeInterval(-Self.click) : Date()
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 450 : 1450))
            if !Task.isCancelled { started = nil }
        }
    }
}
