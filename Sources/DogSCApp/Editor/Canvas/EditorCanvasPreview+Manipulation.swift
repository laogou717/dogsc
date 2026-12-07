import AppKit
import RecorderCore
import SwiftUI

extension CanvasPreview {
    func screenInteractionOverlay(
        scene: FrameScreenScene,
        canvasSize: CGSize,
        contentPosition: NormalizedPoint,
        contentScale: Double,
        scope: EditorCanvasEditScope
    ) -> some View {
        let quad = scene.projectedQuad
        let shape = ProjectedScreenShape(quad: quad)
        var handle = quad.resizeHandlePoint
        if project.timeline.insertedMedia(atOutputTime: playbackController.latestOutputTime) != nil {
            // A cover-fitted portrait/square source can extend beyond the
            // canvas. Keep its resize handle reachable in the visible viewport.
            handle = CompositionPoint(
                x: min(max(handle.x, 6), max(Double(canvasSize.width) - 6, 6)),
                y: min(max(handle.y, 6), max(Double(canvasSize.height) - 6, 6)))
        }
        let bounds = quad.bounds
        let scaleReference = max(min(scene.finalRect.width, scene.finalRect.height), 1)
        let selection = scope.selection ?? .screen
        let chrome = canvasObjectChrome(for: selection, isSelected: true)
        let isResizing = screenScaleOrigin != nil
        let motionClip: ScreenMotionClip? = if case let .screen(.motion(id)) = scope {
            project.timeline.screenMotionClips.first(where: { $0.id == id })
        } else {
            nil
        }
        let tiltsBodyOnDrag = motionClip != nil

        return ZStack(alignment: .topLeading) {
            if let screenDragPreviewImage {
                // 拖动期间由覆盖层直接绘制屏幕内容：与命中形状同一坐标系，零滞后。
                Image(nsImage: screenDragPreviewImage)
                    .resizable()
                    .frame(width: CGFloat(bounds.width), height: CGFloat(bounds.height))
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: CGFloat(scene.cornerRadius),
                            style: .continuous
                        )
                    )
                    .position(x: CGFloat(bounds.midX), y: CGFloat(bounds.midY))
                    .allowsHitTesting(false)
            }
            shape
                .fill(chrome.fillColor)
                .contentShape(shape)
                .overlay {
                    shape.stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                }
                .shadow(color: chrome.glowColor, radius: chrome.glowRadius)
                .animation(.easeOut(duration: 0.18), value: chrome.phase)
                .editorCursor(tiltsBodyOnDrag ? (screenTiltOrigin == nil ? .openHand : .closedHand) : .arrow)
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            EditorDragFrameCoalescer.shared.submit {
                                if tiltsBodyOnDrag, let clip = motionClip {
                                    if screenTiltOrigin == nil {
                                        editorStore.cancelInteraction()
                                        editorStore.beginInteraction(
                                            tool: .editScreenMotion,
                                            selection: .screenMotion(clip.id)
                                        )
                                        screenTiltOrigin = (clip.id, clip.target.rotationX, clip.target.rotationY)
                                    }
                                    guard let origin = screenTiltOrigin else { return }
                                    let x = min(
                                        max(origin.x - Double(value.translation.height) * EditorTiltPad.dragGain,
                                            -EditorTiltPad.maximumX),
                                        EditorTiltPad.maximumX
                                    )
                                    let y = min(
                                        max(origin.y + Double(value.translation.width) * EditorTiltPad.dragGain,
                                            -EditorTiltPad.maximumY),
                                        EditorTiltPad.maximumY
                                    )
                                    editorStore.updateInteraction { project in
                                        guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == origin.id }) else { return }
                                        project.timeline.screenMotionClips[index].target.rotationX = x
                                        project.timeline.screenMotionClips[index].target.rotationY = y
                                    }
                                    return
                                }
                                if screenDragOrigin == nil {
                                    guard beginSceneCanvasInteraction(
                                        scope: scope,
                                        operation: .move
                                    ) else { return }
                                    screenDragOrigin = contentPosition
                                    screenDragScope = scope
                                    screenDragPreviewImage = pausedScreenDragImage(
                                        scope: scope,
                                        scene: scene,
                                        canvasSize: canvasSize
                                    )
                                    screenCompositorSuppressed = screenDragPreviewImage != nil
                                    // 摄像头也改由覆盖层绘制（位于屏幕预览之上），
                                    // 否则屏幕预览会盖住合成帧里的摄像头，层级错乱。
                                    if screenCompositorSuppressed {
                                        cameraDragPreviewImage = pausedCameraDragImage(
                                            canvasSize: canvasSize
                                        )
                                        cameraCompositorSuppressed = cameraDragPreviewImage != nil
                                    }
                                }
                                guard let origin = screenDragOrigin,
                                      let interactionScope = screenDragScope else { return }
                                // 与 CompositionScene 统一语义（内容的几分之几对齐画布
                                // 的几分之几）配套：像素位移按 offset 对 pos 的导数
                                // （画布尺寸 − 内容尺寸）换算；放大时为负值——抓取内容
                                // 右拖等于可见区域左移，始终跟手。
                                let xTravel = abs(canvasSize.width - CGFloat(scene.baseRect.width)) < 1
                                    ? 1
                                    : canvasSize.width - CGFloat(scene.baseRect.width)
                                let yTravel = abs(canvasSize.height - CGFloat(scene.baseRect.height)) < 1
                                    ? 1
                                    : canvasSize.height - CGFloat(scene.baseRect.height)
                                let proposed = NormalizedPoint(
                                    x: min(max(origin.x + Double(value.translation.width / xTravel), 0), 1),
                                    y: min(max(origin.y + Double(value.translation.height / yTravel), 0), 1)
                                )
                                // 屏幕素材吸附画布中心
                                let snapped = CanvasSnapMath.snapped(
                                    proposed,
                                    anchorsX: [0.5],
                                    anchorsY: [0.5],
                                    thresholdX: CanvasSnapMath.normalizedThreshold(
                                        along: xTravel
                                    ),
                                    thresholdY: CanvasSnapMath.normalizedThreshold(
                                        along: yTravel
                                    )
                                )
                                canvasSnapGuideX = snapped.guideX
                                canvasSnapGuideY = snapped.guideY
                                editorStore.updateCanvasPosition(
                                    snapped.point,
                                    scope: interactionScope
                                )
                            }
                        }
                        .onEnded { _ in
                            EditorDragFrameCoalescer.shared.flush()
                            if screenTiltOrigin != nil {
                                commitCanvasInteraction(actionName: "调整屏幕 3D 倾斜")
                                screenTiltOrigin = nil
                                return
                            }
                            if screenDragOrigin != nil {
                                commitCanvasInteraction(
                                    actionName: scope == .screen(.base)
                                        ? "移动屏幕素材"
                                        : "调整屏幕 3D 锚点"
                                )
                            }
                            screenDragOrigin = nil
                            screenDragScope = nil
                            screenCompositorSuppressed = false
                            cameraCompositorSuppressed = false
                            scheduleScreenDragPreviewClear()
                            scheduleCameraDragPreviewClear()
                            canvasSnapGuideX = nil
                            canvasSnapGuideY = nil
                        }
                )
                .onHover {
                    updateCanvasHover(selection, hovering: $0)
                }
                .accessibilityLabel("屏幕素材")
                .accessibilityHint(tiltsBodyOnDrag ? "拖动以调整 3D 倾斜" : "拖动以移动素材")
                .accessibilityValue(
                    String(
                        format: appLocalized("水平 %ld%%，垂直 %ld%%"),
                        Int(contentPosition.x * 100),
                        Int(contentPosition.y * 100)
                    )
                )
                .accessibilityAddTraits([.isButton, .isSelected])
                .accessibilityAction {
                    if let selection = scope.selection {
                        editorStore.selection = selection
                    }
                }

            EditorCanvasHandle(
                active: isResizing
            )
                .position(x: CGFloat(handle.x), y: CGFloat(handle.y))
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                            if screenScaleOrigin == nil {
                                guard beginSceneCanvasInteraction(
                                    scope: scope,
                                    operation: .resize
                                ) else { return }
                                screenScaleOrigin = contentScale
                                screenScaleScope = scope
                                screenDragPreviewImage = pausedScreenDragImage(
                                    scope: scope,
                                    scene: scene,
                                    canvasSize: canvasSize
                                )
                                screenCompositorSuppressed = screenDragPreviewImage != nil
                                if screenCompositorSuppressed {
                                    cameraDragPreviewImage = pausedCameraDragImage(
                                        canvasSize: canvasSize
                                    )
                                    cameraCompositorSuppressed = cameraDragPreviewImage != nil
                                }
                            }
                            guard let origin = screenScaleOrigin,
                                  let interactionScope = screenScaleScope else { return }
                            let delta = quad.semanticResizeDelta(
                                translation: CompositionPoint(
                                    x: Double(value.translation.width),
                                    y: Double(value.translation.height)
                                ),
                                referenceLength: scaleReference
                            )
                            let limits = scope == .screen(.base)
                                && project.timeline.insertedMedia(atOutputTime: playbackController.latestOutputTime) == nil
                                ? 0.7...2.2
                                : 0.25...4
                            editorStore.updateCanvasScale(
                                min(
                                    max(origin + delta * 1.35, limits.lowerBound),
                                    limits.upperBound
                                ),
                                scope: interactionScope
                            )
                        }
}
                        .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                            if screenScaleOrigin != nil {
                                commitCanvasInteraction(
                                    actionName: scope == .screen(.base)
                                        ? "缩放屏幕素材"
                                        : "调整屏幕 3D 大小"
                                )
                            }
                            screenScaleOrigin = nil
                            screenScaleScope = nil
                            screenCompositorSuppressed = false
                            cameraCompositorSuppressed = false
                            scheduleScreenDragPreviewClear()
                            scheduleCameraDragPreviewClear()
                        }
                )
                .accessibilityHidden(true)

            if let clip = motionClip {
                screenAnchorGizmo(clip: clip, scene: scene, canvasSize: canvasSize, scope: scope)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    /// Projected 3D anchor puck right on the screen surface. Dragging the puck
    /// moves the 3D focus/anchor 1:1 under the pointer (auto-switching from
    /// `.automatic` to `.manual`), while dragging anywhere else on the screen
    /// tilts the 3D posture without competing handles.
    func screenAnchorGizmo(
        clip: ScreenMotionClip,
        scene: FrameScreenScene,
        canvasSize: CGSize,
        scope: EditorCanvasEditScope
    ) -> some View {
        let rawX = scene.finalRect.x + scene.finalRect.width * scene.projectionAnchor.x
        let rawY = scene.finalRect.y + scene.finalRect.height * scene.projectionAnchor.y
        let anchorPoint = CGPoint(
            x: min(max(CGFloat(rawX), 14), max(canvasSize.width - 14, 14)),
            y: min(max(CGFloat(rawY), 14), max(canvasSize.height - 14, 14))
        )
        let isDraggingAnchor = screenDragOrigin != nil && screenDragScope == scope
        let active = isDraggingAnchor || isScreenTiltGizmoHovered
        let isAutomatic = clip.origin == .automatic && !isDraggingAnchor

        return ZStack {
            if isDraggingAnchor {
                Path { path in
                    path.move(to: CGPoint(x: anchorPoint.x, y: 0))
                    path.addLine(to: CGPoint(x: anchorPoint.x, y: canvasSize.height))
                    path.move(to: CGPoint(x: 0, y: anchorPoint.y))
                    path.addLine(to: CGPoint(x: canvasSize.width, y: anchorPoint.y))
                }
                .stroke(
                    EditorTheme.accent.opacity(0.45),
                    style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
                )
                .allowsHitTesting(false)
            }

            ZStack {
                Circle()
                    .fill(.white)
                    .overlay {
                        Circle().strokeBorder(
                            active || isAutomatic ? EditorTheme.accent.opacity(0.85) : Color.black.opacity(0.14),
                            lineWidth: active ? 1.5 : 0.75
                        )
                    }
                    .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                    .shadow(color: .black.opacity(0.24), radius: 5, y: 2)
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(active || isAutomatic ? EditorTheme.accent : Color(white: 0.14))
                    .frame(width: 8, height: 8)
            }
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .scaleEffect(isDraggingAnchor ? 1.12 : active ? 1.05 : 1)
            .animation(SpringMotion.micro, value: active)
            .onHover { isScreenTiltGizmoHovered = $0 }
            .editorCursor(isDraggingAnchor ? .closedHand : .pointingHand)
            // Keep the drag & tap gestures strictly on the 38×38 circle BEFORE
            // `.position(...)`: `.position` expands its frame to the entire
            // canvas, so attaching a gesture after it would hijack body drags.
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        EditorDragFrameCoalescer.shared.submit {
                            if screenDragOrigin == nil {
                                editorStore.cancelInteraction()
                                editorStore.beginInteraction(
                                    tool: .editScreenMotion,
                                    selection: .screenMotion(clip.id)
                                )
                                screenDragOrigin = scene.projectionAnchor
                                screenDragScope = scope
                            }
                            guard let origin = screenDragOrigin else { return }
                            let currentClip = project.timeline.screenMotionClips.first(where: { $0.id == clip.id }) ?? clip
                            let recenter = min(max((currentClip.target.scale - 1) / 2, 0), 1) * 0.62
                            let travelX = max((1 - recenter) * Double(canvasSize.width), 40)
                            let travelY = max((1 - recenter) * Double(canvasSize.height), 40)
                            let proposed = NormalizedPoint(
                                x: min(max(origin.x + Double(value.translation.width) / travelX, 0), 1),
                                y: min(max(origin.y + Double(value.translation.height) / travelY, 0), 1)
                            )
                            let snapped = CanvasSnapMath.snapped(
                                proposed,
                                anchorsX: [0.5],
                                anchorsY: [0.5],
                                thresholdX: CanvasSnapMath.normalizedThreshold(along: CGFloat(travelX)),
                                thresholdY: CanvasSnapMath.normalizedThreshold(along: CGFloat(travelY))
                            )
                            canvasSnapGuideX = snapped.guideX
                            canvasSnapGuideY = snapped.guideY
                            editorStore.updateInteraction { project in
                                guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == clip.id }) else { return }
                                project.timeline.screenMotionClips[index].origin = .manual
                                project.timeline.screenMotionClips[index].target.position = snapped.point
                            }
                        }
                    }
                    .onEnded { _ in
                        EditorDragFrameCoalescer.shared.flush()
                        if screenDragOrigin != nil {
                            commitCanvasInteraction(actionName: "调整屏幕 3D 锚点")
                        }
                        screenDragOrigin = nil
                        screenDragScope = nil
                        canvasSnapGuideX = nil
                        canvasSnapGuideY = nil
                    }
            )
            .onTapGesture(count: 2) {
                var updated = editorStore.project
                guard let index = updated.timeline.screenMotionClips.firstIndex(where: { $0.id == clip.id }) else { return }
                updated.timeline.screenMotionClips[index].origin = .manual
                updated.timeline.screenMotionClips[index].target.position = NormalizedPoint(x: 0.5, y: 0.5)
                do {
                    try editorStore.replaceProject(with: updated, actionName: "居中屏幕 3D 锚点")
                } catch {
                    onError(error.localizedDescription)
                }
            }
            .help(appLocalized(isAutomatic ? "自动跟随锚点 · 拖动切换手动定位，双击居中" : "拖动调整 3D 缩放锚点，双击居中"))
            .accessibilityLabel(appLocalized("3D 缩放锚点"))
            .accessibilityHint(appLocalized("拖动调整 3D 缩放锚点"))
            .position(anchorPoint)
        }
    }

    /// Projected zoom focus puck on the monitor canvas when a recording zoom
    /// clip is selected. Matches the 3D anchor puck's visual language and drag
    /// feel: drag to reposition focus (auto-switching `.automatic` → `.manual`),
    /// double-click to center.
    func zoomFocusGizmo(
        clip: ZoomAnimationClip,
        scene: FrameScreenScene,
        canvasSize: CGSize
    ) -> some View {
        let isDraggingFocus = zoomFocusDragOrigin?.id == clip.id
        let liveFocus = clip.origin == .automatic && !isDraggingFocus ? scene.zoomFocus : clip.focus
        let crop = scene.sourceCrop.clamped()
        let normX = (liveFocus.x - crop.x) / max(crop.width, 0.000_1)
        let normY = (liveFocus.y - crop.y) / max(crop.height, 0.000_1)
        let raw = CompositionPoint(
            x: scene.finalRect.x + normX * scene.finalRect.width,
            y: scene.finalRect.y + normY * scene.finalRect.height
        )
        let projected = scene.projectedQuad.project(raw, from: scene.projectionRect) ?? raw
        let focusPoint = CGPoint(
            x: min(max(CGFloat(projected.x), 14), max(canvasSize.width - 14, 14)),
            y: min(max(CGFloat(projected.y), 14), max(canvasSize.height - 14, 14))
        )
        let active = isDraggingFocus || isZoomFocusGizmoHovered
        let isAutomatic = clip.origin == .automatic && !isDraggingFocus

        return ZStack {
            if isDraggingFocus {
                Path { path in
                    path.move(to: CGPoint(x: focusPoint.x, y: 0))
                    path.addLine(to: CGPoint(x: focusPoint.x, y: canvasSize.height))
                    path.move(to: CGPoint(x: 0, y: focusPoint.y))
                    path.addLine(to: CGPoint(x: canvasSize.width, y: focusPoint.y))
                }
                .stroke(
                    EditorTheme.accent.opacity(0.45),
                    style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
                )
                .allowsHitTesting(false)
            }

            ZStack {
                Circle()
                    .fill(.white)
                    .overlay {
                        Circle().strokeBorder(
                            active || isAutomatic ? EditorTheme.accent.opacity(0.85) : Color.black.opacity(0.14),
                            lineWidth: active ? 1.5 : 0.75
                        )
                    }
                    .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                    .shadow(color: .black.opacity(0.24), radius: 5, y: 2)
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(active || isAutomatic ? EditorTheme.accent : Color(white: 0.14))
                    .frame(width: 8, height: 8)
            }
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .scaleEffect(isDraggingFocus ? 1.12 : active ? 1.05 : 1)
            .animation(SpringMotion.micro, value: active)
            .onHover { isZoomFocusGizmoHovered = $0 }
            .editorCursor(isDraggingFocus ? .closedHand : .pointingHand)
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        EditorDragFrameCoalescer.shared.submit {
                            if zoomFocusDragOrigin == nil {
                                editorStore.cancelInteraction()
                                editorStore.beginInteraction(
                                    tool: .editZoom,
                                    selection: .zoom(clip.id)
                                )
                                zoomFocusDragOrigin = (clip.id, liveFocus)
                            }
                            guard let origin = zoomFocusDragOrigin else { return }
                            let travelX = max(scene.baseRect.width, 40)
                            let travelY = max(scene.baseRect.height, 40)
                            let proposed = NormalizedPoint(
                                x: min(max(origin.focus.x + Double(value.translation.width) / travelX * crop.width, 0), 1),
                                y: min(max(origin.focus.y + Double(value.translation.height) / travelY * crop.height, 0), 1)
                            )
                            let snapped = CanvasSnapMath.snapped(
                                proposed,
                                anchorsX: [0.5],
                                anchorsY: [0.5],
                                thresholdX: CanvasSnapMath.normalizedThreshold(along: CGFloat(travelX)),
                                thresholdY: CanvasSnapMath.normalizedThreshold(along: CGFloat(travelY))
                            )
                            canvasSnapGuideX = snapped.guideX
                            canvasSnapGuideY = snapped.guideY
                            editorStore.updateInteraction { project in
                                guard let index = project.zoomAnimations.firstIndex(where: { $0.id == clip.id }) else { return }
                                project.zoomAnimations[index].origin = .manual
                                project.zoomAnimations[index].focus = snapped.point
                                    .constrained(to: ZoomViewportTransform.focusEdgeInset)
                            }
                        }
                    }
                    .onEnded { _ in
                        EditorDragFrameCoalescer.shared.flush()
                        if zoomFocusDragOrigin != nil {
                            commitCanvasInteraction(actionName: "调整缩放焦点")
                        }
                        zoomFocusDragOrigin = nil
                        canvasSnapGuideX = nil
                        canvasSnapGuideY = nil
                    }
            )
            .onTapGesture(count: 2) {
                var updated = editorStore.project
                guard let index = updated.zoomAnimations.firstIndex(where: { $0.id == clip.id }) else { return }
                updated.zoomAnimations[index].origin = .manual
                updated.zoomAnimations[index].focus = NormalizedPoint(x: 0.5, y: 0.5)
                do {
                    try editorStore.replaceProject(with: updated, actionName: "居中缩放焦点")
                } catch {
                    onError(error.localizedDescription)
                }
            }
            .help(appLocalized(isAutomatic ? "自动跟随焦点 · 拖动切换手动定位，双击居中" : "拖动调整缩放焦点，双击居中"))
            .accessibilityLabel(appLocalized("缩放焦点"))
            .accessibilityHint(appLocalized("拖动调整缩放焦点"))
            .position(focusPoint)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    @ViewBuilder
    func cameraTarget(in scene: FrameScene, canvasSize: CGSize, activeTick: EditorPlaybackRenderTick?,
                              scope: EditorCanvasEditScope) -> some View {
        if let camera = scene.camera, camera.opacity > 0,
           hasCameraTrack || activeTick?.sourceFrame?.usesPrimaryFrameForCamera == true {
            cameraInteractionOverlay(in: canvasSize,
                evaluation: CameraSceneEvaluation(rect: camera.rect, cornerRadius: camera.cornerRadius,
                    borderWidth: camera.borderWidth, opacity: camera.opacity),
                isAvailable: activeTick?.cameraIsAvailable == true, scope: scope, dragPreviewImage: cameraDragPreviewImage,
                allowsDetachedPreview: scene.videos.isEmpty && scene.animations.isEmpty && scene.stickers.isEmpty && scene.subtitle == nil)
        }
    }

    @ViewBuilder
    func cameraInteractionOverlay(
        in size: CGSize,
        evaluation: CameraSceneEvaluation,
        isAvailable: Bool,
        scope: EditorCanvasEditScope,
        dragPreviewImage: NSImage?,
        allowsDetachedPreview: Bool = true
    ) -> some View {
        let effectiveSize = scope.scale(in: interactionSceneProject) ?? interactionSceneProject.camera.size
        let effectivePosition = scope.position(in: interactionSceneProject) ?? interactionSceneProject.camera.position
        let selection = scope.selection ?? .camera
        let isSelected = editorStore.selection == selection
        let chrome = canvasObjectChrome(for: selection, isSelected: isSelected)
        let isResizing = cameraSizeOrigin != nil
        let base = min(size.width, size.height)
        let width = CGFloat(evaluation.rect.width)
        let height = CGFloat(evaluation.rect.height)
        let cameraBorderWidth = CGFloat(evaluation.borderWidth)
        let cameraOuterSize = CGSize(
            width: width + cameraBorderWidth * 2,
            height: height + cameraBorderWidth * 2
        )
        let cameraOuterRadius = CGFloat(evaluation.cornerRadius) + cameraBorderWidth

        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: cameraOuterRadius, style: .continuous)
                .fill(chrome.fillColor)
            .frame(width: cameraOuterSize.width, height: cameraOuterSize.height)
            .overlay {
                if let dragPreviewImage {
                    // 拖动期间由覆盖层直接绘制摄像头内容：与选择框同一坐标系，
                    // 零滞后；合成帧此时不含摄像头层（suppressCameraContent）。
                    Image(nsImage: dragPreviewImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: height)
                        .clipShape(
                            RoundedRectangle(
                                cornerRadius: CGFloat(evaluation.cornerRadius),
                                style: .continuous
                            )
                        )
                        .overlay {
                            if cameraBorderWidth > 0.5 {
                                RoundedRectangle(
                                    cornerRadius: CGFloat(evaluation.cornerRadius),
                                    style: .continuous
                                )
                                .stroke(.white, lineWidth: cameraBorderWidth)
                            }
                        }
                        .frame(width: cameraOuterSize.width, height: cameraOuterSize.height)
                        .allowsHitTesting(false)
                }
                if chrome.showsOutline {
                    RoundedRectangle(cornerRadius: cameraOuterRadius, style: .continuous)
                        .stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                }
            }
            .shadow(color: chrome.glowColor, radius: chrome.glowRadius)
            .contentShape(RoundedRectangle(cornerRadius: cameraOuterRadius, style: .continuous))
            .gesture(
                // 必须用全局坐标系：覆盖层本身会跟随拖动移动，局部坐标系会随视图
                // 一起动，translation 被自身移动污染形成正反馈振荡（拖得越远越抖）。
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                        guard cameraSizeOrigin == nil else { return }
                        if cameraDragOrigin == nil {
                            guard beginSceneCanvasInteraction(
                                scope: scope,
                                operation: .move
                            ) else { return }

                            cameraDragOrigin = effectivePosition
                            cameraDragScope = scope
                            cameraDragPreviewImage = allowsDetachedPreview ? pausedCameraDragImage(
                                canvasSize: size
                            ) : nil
                            cameraCompositorSuppressed = cameraDragPreviewImage != nil
                        }
                        guard let origin = cameraDragOrigin,
                              let interactionScope = cameraDragScope else { return }
                        guard hypot(value.translation.width, value.translation.height) >= 2 else { return }
                        let base = Double(min(size.width, size.height))
                        let travelX = size.width - width - CGFloat(CompositionSceneEvaluator.cameraEdgeInset(
                            canvas: Double(size.width), camera: Double(width), base: base,
                            style: interactionSceneProject.camera, styleScale: Double(previewRenderScale(for: size)))) * 2
                        let travelY = size.height - height - CGFloat(CompositionSceneEvaluator.cameraEdgeInset(
                            canvas: Double(size.height), camera: Double(height), base: base,
                            style: interactionSceneProject.camera, styleScale: Double(previewRenderScale(for: size)))) * 2
                        let proposed = NormalizedPoint(
                            x: min(
                                max(
                                    origin.x
                                        + Double(value.translation.width / max(travelX, 1)),
                                    0
                                ),
                                1
                            ),
                            y: min(
                                max(
                                    origin.y
                                        + Double(value.translation.height / max(travelY, 1)),
                                    0
                                ),
                                1
                            )
                        )
                        // 摄像头吸附画布中心与四边停靠位
                        let snapped = CanvasSnapMath.snapped(
                            proposed,
                            anchorsX: [0, 0.5, 1],
                            anchorsY: [0, 0.5, 1],
                            thresholdX: CanvasSnapMath.normalizedThreshold(
                                along: size.width - width
                            ),
                            thresholdY: CanvasSnapMath.normalizedThreshold(
                                along: size.height - height
                            )
                        )
                        canvasSnapGuideX = snapped.guideX
                        canvasSnapGuideY = snapped.guideY
                        editorStore.updateCanvasPosition(
                            snapped.point,
                            scope: interactionScope
                        )
                    }
}
                    .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                        if cameraDragOrigin != nil {
                            commitCanvasInteraction(
                                actionName: scope.isCameraMotion ? "调整摄像运动位置" : "移动摄像头"
                            )
                        }
                        cameraDragOrigin = nil
                        cameraDragScope = nil
                        // 立刻让合成帧带摄像头重渲染；覆盖图保留到落地回调或超时兜底
                        cameraCompositorSuppressed = false
                        scheduleCameraDragPreviewClear()
                        canvasSnapGuideX = nil
                        canvasSnapGuideY = nil
                    }
            )
            .onHover { updateCanvasHover(selection, hovering: $0) }
            .contextMenu {
                Button {
                    editorStore.selection = .camera
                    editorStore.sceneEditingSegmentID = project.timeline.recordingSegment(atOutputTime: playbackController.latestOutputTime)?.id
                    let mirrored = editorCameraBinding(store: editorStore, keyPath: \.isMirrored,
                        actionName: "切换摄像头镜像", onError: onError)
                    mirrored.wrappedValue.toggle()
                } label: {
                    Label(appLocalized("镜像摄像头"), systemImage: interactionSceneProject.camera.isMirrored ? "checkmark" : "flip.horizontal")
                }
            }
            .accessibilityLabel("摄像头画面")
            .accessibilityHint("拖动以移动，拖右下角圆点调整大小")
            .accessibilityValue(
                String(
                    format: appLocalized("水平 %ld%%，垂直 %ld%%，大小 %ld%%"),
                    Int(effectivePosition.x * 100),
                    Int(effectivePosition.y * 100),
                    Int(effectiveSize * 100)
                )
            )
            .accessibilityAddTraits(
                isSelected ? [.isButton, .isSelected] : .isButton
            )
            .accessibilityAction {
                if let selection = scope.selection {
                    editorStore.selection = selection

                }
            }

            if isSelected {
                EditorCanvasHandle(
                    active: isResizing
                )
                    .offset(x: 15, y: 15)
                    .gesture(
                        // 同摄像头拖动：把手随视图移动，必须全局坐标系避免振荡。
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                                cameraDragOrigin = nil
                                cameraDragScope = nil
                                if cameraSizeOrigin == nil {
                                    guard beginSceneCanvasInteraction(
                                        scope: scope,
                                        operation: .resize
                                    ) else { return }
                                    cameraSizeOrigin = effectiveSize
                                    cameraSizeScope = scope
                                    cameraDragPreviewImage = allowsDetachedPreview ? pausedCameraDragImage(
                                        canvasSize: size
                                    ) : nil
                                    cameraCompositorSuppressed = cameraDragPreviewImage != nil
                                }
                                guard let origin = cameraSizeOrigin,
                                      let interactionScope = cameraSizeScope else { return }
                                let delta = Double(
                                    (value.translation.width + value.translation.height)
                                        / max(base, 1)
                                )
                                let limits = scope.isCameraMotion ? 0.05...1 : 0.05...0.8
                                editorStore.updateCanvasScale(
                                    min(max(origin + delta * 1.2, limits.lowerBound), limits.upperBound),
                                    scope: interactionScope
                                )
                            }
}
                            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                                if cameraSizeOrigin != nil {
                                    commitCanvasInteraction(
                                        actionName: scope.isCameraMotion ? "调整摄像运动大小" : "调整摄像头大小"
                                    )
                                }
                                cameraSizeOrigin = nil
                                cameraSizeScope = nil
                                cameraCompositorSuppressed = false
                                scheduleCameraDragPreviewClear()
                            }
                    )
                    .accessibilityHidden(true)
            }
        }
        .frame(width: cameraOuterSize.width, height: cameraOuterSize.height)
        .position(x: evaluation.rect.midX, y: evaluation.rect.midY)
        .frame(width: size.width, height: size.height)
        .opacity(isAvailable ? evaluation.opacity : 0)
        // 摄像头不可用/隐藏的时间段：透明 overlay 不得继续拦截画布拖拽与点选。
        .allowsHitTesting(isAvailable)
    }

    func handleCanvasPinch(_ event: EditorCanvasPinchEvent) -> Bool {
        guard showsEditingControls, !isCropping else { return false }
        switch event {
        case let .began(totalMagnification), let .changed(totalMagnification):
            return beginOrUpdateCanvasPinch(totalMagnification: totalMagnification)
        case .ended:
            EditorDragFrameCoalescer.shared.flush()
            guard let active = canvasPinchSelection else { return false }
            let actionName: String = switch active {
            case .screenMotion: "调整屏幕 3D 大小"
            case .zoom: "调整缩放比例"
            default: "缩放屏幕素材"
            }
            commitCanvasInteraction(actionName: actionName)
            canvasPinchSelection = nil
            canvasPinchOriginScale = nil
            return true
        case .cancelled:
            EditorDragFrameCoalescer.shared.flush()
            guard canvasPinchSelection != nil else { return false }
            editorStore.cancelInteraction()
            canvasPinchSelection = nil
            canvasPinchOriginScale = nil
            return true
        }
    }

    private func beginOrUpdateCanvasPinch(totalMagnification: Double) -> Bool {
        let target: EditorSelection
        let originScale: Double
        if let active = canvasPinchSelection, let savedOrigin = canvasPinchOriginScale {
            target = active
            originScale = savedOrigin
        } else {
            switch editorStore.selection {
            case let .screenMotion(id):
                guard let clip = project.timeline.screenMotionClips.first(where: { $0.id == id }) else {
                    return false
                }
                target = .screenMotion(id)
                originScale = clip.target.scale
            case let .zoom(id):
                guard let clip = project.zoomAnimations.first(where: { $0.id == id }) else {
                    return false
                }
                target = .zoom(id)
                originScale = clip.scale
            case .screen, .canvas, nil:
                target = .screen
                originScale = editorStore.sceneEditingPreviewProject.canvas.contentScale
            default:
                return false
            }
            editorStore.cancelInteraction()
            switch target {
            case let .screenMotion(id):
                editorStore.beginInteraction(tool: .editScreenMotion, selection: .screenMotion(id))
            case let .zoom(id):
                editorStore.beginInteraction(tool: .editZoom, selection: .zoom(id))
            default:
                guard beginSceneCanvasInteraction(scope: .screen(.base), operation: .resize) else {
                    return false
                }
            }
            canvasPinchSelection = target
            canvasPinchOriginScale = originScale
        }

        let factor = exp(totalMagnification)
        guard factor.isFinite, factor > 0 else { return true }
        let insertedMedia = project.timeline.insertedMedia(atOutputTime: playbackController.latestOutputTime) != nil

        EditorDragFrameCoalescer.shared.submit {
            switch target {
            case let .screenMotion(id):
                editorStore.updateInteraction { project in
                    guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == id }) else { return }
                    project.timeline.screenMotionClips[index].target.scale = min(max(originScale * factor, 0.25), 4)
                }
            case let .zoom(id):
                editorStore.updateInteraction { project in
                    guard let index = project.zoomAnimations.firstIndex(where: { $0.id == id }) else { return }
                    project.zoomAnimations[index].scale = min(max(originScale * factor, 1), 6)
                }
            default:
                let limits: ClosedRange<Double> = insertedMedia ? 0.25...4 : 0.7...2.2
                editorStore.updateCanvasScale(
                    min(max(originScale * factor, limits.lowerBound), limits.upperBound),
                    scope: .screen(.base)
                )
            }
        }
        return true
    }
}

enum EditorCanvasPinchEvent {
    case began(Double)
    case changed(Double)
    case ended
    case cancelled
}

/// Passive AppKit monitor that delivers trackpad two-finger pinch (`NSEvent.magnify`)
/// gestures strictly when the pointer is over the monitor canvas, leaving timeline
/// pinch-to-zoom completely unaffected.
struct EditorCanvasPinchBridge: NSViewRepresentable {
    let isEnabled: Bool
    let onMagnify: (EditorCanvasPinchEvent) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PinchAnchorNSView {
        let view = PinchAnchorNSView()
        context.coordinator.anchor = view
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onMagnify = onMagnify
        context.coordinator.installIfNeeded()
        return view
    }

    func updateNSView(_ view: PinchAnchorNSView, context: Context) {
        context.coordinator.anchor = view
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onMagnify = onMagnify
        context.coordinator.installIfNeeded()
    }

    static func dismantleNSView(_ view: PinchAnchorNSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    final class PinchAnchorNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        weak var anchor: NSView?
        var isEnabled = false
        var onMagnify: ((EditorCanvasPinchEvent) -> Bool)?
        private var monitor: Any?
        private var isTrackingGesture = false
        private var accumulatedMagnification: Double = 0

        func installIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event) ? nil : event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if isTrackingGesture {
                isTrackingGesture = false
                accumulatedMagnification = 0
                _ = onMagnify?(.cancelled)
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard isEnabled,
                  NSApp.modalWindow == nil,
                  let anchor,
                  let window = anchor.window,
                  event.window === window else {
                if isTrackingGesture {
                    isTrackingGesture = false
                    accumulatedMagnification = 0
                    _ = onMagnify?(.cancelled)
                }
                return false
            }
            let local = anchor.convert(event.locationInWindow, from: nil)
            let inside = anchor.bounds.contains(local)
            guard inside || isTrackingGesture else { return false }

            switch event.phase {
            case .began:
                accumulatedMagnification = event.magnification
                let handled = onMagnify?(.began(accumulatedMagnification)) ?? false
                isTrackingGesture = handled
                if !handled { accumulatedMagnification = 0 }
                return handled
            case .changed:
                accumulatedMagnification += event.magnification
                let handled = onMagnify?(.changed(accumulatedMagnification)) ?? false
                if handled {
                    isTrackingGesture = true
                } else {
                    accumulatedMagnification = 0
                }
                return handled
            case .ended:
                guard isTrackingGesture else { return false }
                isTrackingGesture = false
                accumulatedMagnification = 0
                return onMagnify?(.ended) ?? false
            case .cancelled:
                guard isTrackingGesture else { return false }
                isTrackingGesture = false
                accumulatedMagnification = 0
                return onMagnify?(.cancelled) ?? false
            default:
                if abs(event.magnification) > 0.000_1 {
                    accumulatedMagnification += event.magnification
                    let handled = onMagnify?(.changed(accumulatedMagnification)) ?? false
                    if handled {
                        isTrackingGesture = true
                    } else {
                        accumulatedMagnification = 0
                    }
                    return handled
                }
                return false
            }
        }
    }
}
