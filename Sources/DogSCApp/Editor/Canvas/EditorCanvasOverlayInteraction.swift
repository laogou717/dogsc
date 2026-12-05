import RecorderCore
import SwiftUI

/// The outline and handle hit areas use the same canvas-local quad. No handle
/// view participates in SwiftUI layout, so resizing cannot move its origin.
private struct MosaicSelectionHitShape: Shape {
    let quad: ProjectedScreenQuad
    let showsHandles: Bool

    func path(in rect: CGRect) -> Path {
        var path = ProjectedScreenShape(quad: quad).path(in: rect)
        if showsHandles {
            for corner in OverlayResizeCorner.allCases {
                let point = mosaicCornerPoint(corner, in: quad)
                path.addRect(CGRect(x: point.x - 15, y: point.y - 15,
                                    width: 30, height: 30))
            }
        }
        return path
    }
}

private func mosaicCornerPoint(
    _ corner: OverlayResizeCorner,
    in quad: ProjectedScreenQuad
) -> CGPoint {
    switch corner {
    case .topLeft: return CGPoint(x: quad.topLeft.x, y: quad.topLeft.y)
    case .topRight: return CGPoint(x: quad.topRight.x, y: quad.topRight.y)
    case .bottomRight: return CGPoint(x: quad.bottomRight.x, y: quad.bottomRight.y)
    case .bottomLeft: return CGPoint(x: quad.bottomLeft.x, y: quad.bottomLeft.y)
    }
}

extension CanvasPreview {
    @ViewBuilder
    func mosaicSelectionTargets(
        scene: FrameScene,
        canvasSize: CGSize,
        time: TimeInterval
    ) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(
                project.timeline.mosaicClips.filter { $0.timing.contains(time) }
            ) { clip in
                if let quad = mosaicSelectionQuad(
                    clip: clip,
                    screen: scene.screen
                ) {
                    let selection = EditorSelection.mosaic(clip.id)
                    let selected = editorStore.selection == selection
                    let chrome = canvasObjectChrome(for: selection)
                    Canvas { context, size in
                        let outline = ProjectedScreenShape(quad: quad).path(
                            in: CGRect(origin: .zero, size: size)
                        )
                        context.fill(outline, with: .color(chrome.fillColor))
                        if chrome.showsOutline {
                            context.stroke(outline, with: .color(chrome.strokeColor),
                                           lineWidth: chrome.lineWidth)
                        }
                        if selected {
                            let isResizing = overlayResizeSelection == selection
                            for corner in OverlayResizeCorner.allCases {
                                let point = mosaicCornerPoint(corner, in: quad)
                                let radius: CGFloat = isResizing ? 8.4 : 7
                                let dot = Path(ellipseIn: CGRect(
                                    x: point.x - radius, y: point.y - radius,
                                    width: radius * 2, height: radius * 2
                                ))
                                context.fill(dot, with: .color(EditorTheme.selectionTint))
                                context.stroke(dot,
                                               with: .color(Color.white),
                                               lineWidth: isResizing ? 2.5 : 2)
                            }
                        }
                    }
                        .frame(width: canvasSize.width, height: canvasSize.height)
                        .contentShape(MosaicSelectionHitShape(
                            quad: quad, showsHandles: selected
                        ))
                        .onTapGesture {
                            onCanvasFocused()
                            editorStore.selection = selection
                        }
                        .gesture(mosaicSelectionGesture(
                            clip: clip,
                            quad: quad,
                            selected: selected,
                            screen: scene.screen
                        ))
                        .onHover {
                            updateCanvasHover(selection, hovering: $0)
                        }
                        .accessibilityLabel(
                            appLocalized(clip.style == .spotlight ? "突出区域" : "柔化区域")
                        )
                        .accessibilityHint("点击以选中，拖动以调整位置")
                        .accessibilityAddTraits(
                            selected ? [.isButton, .isSelected] : .isButton
                        )
                        .accessibilityAction {
                            editorStore.selection = selection
                        }
                        .transaction { $0.animation = nil }
                        .zIndex(selected ? 1 : 0)
                }
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    @ViewBuilder
    func frontOverlaySelectionTargets<CameraInset: View>(
        scene: FrameScene, canvasSize: CGSize, @ViewBuilder cameraInset: () -> CameraInset) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(scene.stickers, id: \.id) { sticker in
                let width = canvasSize.width * sticker.width * sticker.scale
                let sourceSize = resolvedStickerImages[sticker.relativePath]?.size
                    ?? NSSize(width: 1, height: 1)
                let height = width * max(sourceSize.height, 1)
                    / max(sourceSize.width, 1)
                let center = CGPoint(
                    x: canvasSize.width * (sticker.position.x + sticker.offset.x),
                    y: canvasSize.height * (sticker.position.y + sticker.offset.y)
                )
                let selection = EditorSelection.sticker(sticker.id)
                let selected = editorStore.selection == selection
                let chrome = canvasObjectChrome(for: selection)
                // Keep authored sticker order in the rendered frame, but lift
                // the selected sticker's transparent interaction chrome above
                // later stickers and the progress hit surface. Otherwise a
                // lower sticker selected from the timeline/inspector becomes
                // impossible to move, resize or rotate wherever it overlaps a
                // higher layer.
                let interactionZIndex = selected && scene.videos.isEmpty
                    ? 10_000.0
                    : Double(sticker.layerIndex) * 4 + 1
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(chrome.fillColor)
                    .contentShape(Rectangle())
                    .overlay {
                        if chrome.showsOutline {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                        }
                    }
                    .shadow(color: chrome.glowColor, radius: chrome.glowRadius)
                    .frame(width: width, height: height)
                    .rotationEffect(.radians(sticker.rotationRadians))
                    .gesture(overlayMoveGesture(
                        selection: selection,
                        canvasSize: canvasSize,
                        elementSize: CGSize(width: width, height: height),
                        onClick: { point in
                            selectSticker(at: point, scene: scene, canvasSize: canvasSize)
                        }
                    ))
                    .onHover {
                        updateCanvasHover(selection, hovering: $0)
                    }
                    .accessibilityLabel("贴图")
                    .accessibilityHint("点击以选中，拖动以调整位置")
                    .accessibilityAddTraits(
                        selected ? [.isButton, .isSelected] : .isButton
                    )
                    .accessibilityAction {
                        editorStore.selection = selection
                    }
                    .position(center)
                    .zIndex(interactionZIndex)
                if selected {
                    ForEach(OverlayResizeCorner.allCases) { corner in
                        let isResizing = overlayResizeSelection == selection
                        let point = stickerHandlePoint(
                            corner,
                            center: center,
                            size: CGSize(width: width, height: height),
                            rotation: sticker.rotationRadians
                        )
                        EditorCanvasHandle(active: isResizing, size: 9)
                            .highPriorityGesture(stickerResizeGesture(
                                id: sticker.id,
                                center: center,
                                handle: point
                            ))
                            .position(point)
                            .zIndex(interactionZIndex + 1)
                    }

                    // Rotation: one small round dot in the handles' own
                    // style, a short way above the top edge. No stem, no glyph.
                    let rotationGeometry = stickerRotationHandleGeometry(
                        center: center,
                        size: CGSize(width: width, height: height),
                        rotation: sticker.rotationRadians,
                        canvasSize: canvasSize
                    )
                    EditorCanvasRotationDot(
                        active: stickerRotationOrigin?.id == sticker.id
                    )
                        .highPriorityGesture(stickerRotationGesture(
                            id: sticker.id,
                            center: center,
                            handle: rotationGeometry.handle
                        ))
                        .help("拖动旋转贴图")
                        .accessibilityHidden(true)
                        .position(rotationGeometry.handle)
                        .zIndex(interactionZIndex + 2)
                }
            }

            cameraInset()
            videoSelectionTargets(scene: scene, canvasSize: canvasSize)
            animationSelectionTargets(scene: scene, canvasSize: canvasSize)
            subtitleSelectionTarget(scene: scene, canvasSize: canvasSize)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .coordinateSpace(.named(Self.stickerTargetCoordinateSpace))
    }

    /// EDT-054: overlay videos — click to select, drag to move, corners resize.
    @ViewBuilder
    func videoSelectionTargets(scene: FrameScene, canvasSize: CGSize) -> some View {
        ForEach(scene.videos, id: \.id) { video in
            let width = canvasSize.width * video.width
            let height = width * video.aspect
            let center = CGPoint(x: canvasSize.width * video.position.x, y: canvasSize.height * video.position.y)
            let selection = EditorSelection.videoClip(video.id)
            let selected = editorStore.selection == selection
            let chrome = canvasObjectChrome(for: selection)
            let zIndex = Double(video.layerIndex) * 4
            let mask = ContinuousCornerShape(radius: min(width, height) * video.maskRadiusFraction)
            mask
                .fill(chrome.fillColor)
                .contentShape(mask)
                .overlay {
                    if chrome.showsOutline {
                        mask.stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                    }
                }
                .frame(width: width, height: height)
                .gesture(overlayMoveGesture(
                    selection: selection,
                    canvasSize: canvasSize,
                    elementSize: CGSize(width: width, height: height),
                    onClick: { _ in editorStore.selection = selection }
                ))
                .onHover { updateCanvasHover(selection, hovering: $0) }
                .accessibilityLabel("视频")
                .position(center)
                .zIndex(zIndex)
            if selected {
                ForEach(OverlayResizeCorner.allCases) { corner in
                    let point = stickerHandlePoint(corner, center: center, size: CGSize(width: width, height: height), rotation: 0)
                    EditorCanvasHandle(active: overlayResizeSelection == selection)
                        .highPriorityGesture(videoResizeGesture(id: video.id, center: center))
                        .position(point)
                        .zIndex(zIndex + 0.1)
                }
            }
        }
    }

    func videoResizeGesture(id: UUID, center: CGPoint) -> some Gesture {
        let selection = EditorSelection.videoClip(id)
        return DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.stickerTargetCoordinateSpace))
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                    if overlayResizeSelection != selection {
                        onCanvasFocused()
                        overlayResizeSelection = selection
                        editorStore.beginInteraction(tool: .select, selection: selection)
                    }
                    guard let original = editorStore.project.timeline.videoClips.first(where: { $0.id == id })?.width else { return }
                    let start = max(hypot(value.startLocation.x - center.x, value.startLocation.y - center.y), 1)
                    let now = hypot(value.location.x - center.x, value.location.y - center.y)
                    let width = min(max(original * Double(now / start), 0.08), 2)
                    editorStore.updateInteraction { project in
                        guard let i = project.timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
                        project.timeline.videoClips[i].width = width
                    }
                }
            }
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                overlayResizeSelection = nil
                _ = try? editorStore.commitInteraction(actionName: "调整视频大小")
            }
    }

    /// EDT-054: the visible subtitle can be selected and dragged up/down;
    /// the position is shared by every subtitle (a style, not per line).
    @ViewBuilder
    func subtitleSelectionTarget(scene: FrameScene, canvasSize: CGSize) -> some View {
        if let subtitle = scene.subtitle,
           let rect = SubtitleRasterizer.boxRect(for: subtitle, canvasSize: canvasSize) {
            let selection = EditorSelection.subtitle(subtitle.cueID)
            let chrome = canvasObjectChrome(for: selection)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(chrome.fillColor)
                .overlay {
                    if chrome.showsOutline {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                    }
                }
                .contentShape(Rectangle())
                .frame(width: rect.width, height: rect.height)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.stickerTargetCoordinateSpace))
                        .onChanged { value in
                            EditorDragFrameCoalescer.shared.submit {
                                if overlayDragSelection != selection {
                                    onCanvasFocused()
                                    overlayDragSelection = selection
                                    overlayDragOrigin = NormalizedPoint(x: 0, y: editorStore.project.timeline.subtitleStyle.bottomMargin)
                                    editorStore.beginInteraction(tool: .select, selection: selection)
                                }
                                guard let origin = overlayDragOrigin else { return }
                                let margin = min(max(origin.y - value.translation.height / max(canvasSize.height, 1), 0.01), 0.9)
                                editorStore.updateInteraction { $0.timeline.subtitleStyle.bottomMargin = margin }
                            }
                        }
                        .onEnded { value in
                            EditorDragFrameCoalescer.shared.flush()
                            overlayDragSelection = nil
                            overlayDragOrigin = nil
                            if hypot(value.translation.width, value.translation.height) < 3 {
                                editorStore.cancelInteraction()
                                editorStore.selection = selection
                            } else {
                                _ = try? editorStore.commitInteraction(actionName: "移动字幕")
                            }
                        }
                )
                .onHover { updateCanvasHover(selection, hovering: $0) }
                .accessibilityLabel("字幕")
                .position(x: rect.midX, y: rect.midY)
                .zIndex(Double.greatestFiniteMagnitude)
        }
    }

    /// EDT-053: Rive clips render into a canvas-aspect frame scaled by width.
    @ViewBuilder
    func animationSelectionTargets(scene: FrameScene, canvasSize: CGSize) -> some View {
        ForEach(scene.animations, id: \.id) { animation in
            let width = canvasSize.width * animation.width
            let height = width * canvasSize.height / max(canvasSize.width, 1)
            let center = CGPoint(
                x: canvasSize.width * animation.position.x,
                y: canvasSize.height * animation.position.y
            )
            let selection = EditorSelection.animation(animation.id)
            let selected = editorStore.selection == selection
            let chrome = canvasObjectChrome(for: selection)
            let zIndex = selected && scene.videos.isEmpty && !animation.hostsCamera ? 20_000.0 : Double(animation.layerIndex) * 4 + 2
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(chrome.fillColor)
                .contentShape(Rectangle())
                .overlay {
                    if chrome.showsOutline {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(chrome.strokeColor, lineWidth: chrome.lineWidth)
                    }
                }
                .frame(width: width, height: height)
                .gesture(overlayMoveGesture(
                    selection: selection,
                    canvasSize: canvasSize,
                    elementSize: CGSize(width: width, height: height),
                    onClick: { _ in editorStore.selection = selection }
                ))
                .onHover { updateCanvasHover(selection, hovering: $0) }
                .accessibilityLabel("动效")
                .accessibilityHint("点击以选中，拖动以调整位置")
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { editorStore.selection = selection }
                .position(center)
                .zIndex(zIndex)
        }
    }

    func animationHandles(_ animation: FrameAnimationScene, canvasSize: CGSize) -> some View {
        let center = CGPoint(x: canvasSize.width * animation.position.x, y: canvasSize.height * animation.position.y)
        let size = CGSize(width: canvasSize.width * animation.width, height: canvasSize.height * animation.width)
        return ZStack(alignment: .topLeading) {
            ForEach(OverlayResizeCorner.allCases) { corner in
                let point = stickerHandlePoint(corner, center: center, size: size, rotation: 0)
                EditorCanvasHandle(active: overlayResizeSelection == .animation(animation.id))
                    .highPriorityGesture(animationResizeGesture(id: animation.id, center: center))
                    .position(x: min(max(point.x, 7), max(canvasSize.width - 7, 7)),
                              y: min(max(point.y, 7), max(canvasSize.height - 7, 7)))
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .coordinateSpace(name: "editor.canvas.animation-handles")
    }

    /// Corner drag scales around the centre; width follows the pointer's
    /// distance from the centre relative to the handle's starting distance.
    func animationResizeGesture(id: UUID, center: CGPoint) -> some Gesture {
        let selection = EditorSelection.animation(id)
        return DragGesture(minimumDistance: 1, coordinateSpace: .named("editor.canvas.animation-handles"))
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                    if overlayResizeSelection != selection {
                        onCanvasFocused()
                        overlayResizeSelection = selection
                        editorStore.beginInteraction(tool: .select, selection: selection)
                    }
                    guard let original = editorStore.project.timeline.animationClips
                        .first(where: { $0.id == id })?.width else { return }
                    // The handle itself moves as the clip resizes and the gesture
                    // is rebuilt each frame; measure from the stable press point.
                    let startDistance = max(hypot(value.startLocation.x - center.x, value.startLocation.y - center.y), 1)
                    let distance = hypot(value.location.x - center.x, value.location.y - center.y)
                    let width = min(max(original * Double(distance / startDistance), 0.05), 2)
                    editorStore.updateInteraction { project in
                        guard let index = project.timeline.animationClips.firstIndex(where: { $0.id == id }) else { return }
                        project.timeline.animationClips[index].width = width
                    }
                }
            }
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                overlayResizeSelection = nil
                do {
                    _ = try editorStore.commitInteraction(actionName: "调整动效大小")
                } catch {
                    editorStore.cancelInteraction()
                    onError(error.localizedDescription)
                }
            }
    }

    static let stickerTargetCoordinateSpace = "editor.canvas.sticker-targets"

    func stickerIDs(at point: CGPoint, scene: FrameScene, canvasSize: CGSize) -> [UUID] {
        scene.stickers
            .filter { sticker in
                let width = canvasSize.width * sticker.width * sticker.scale
                let sourceSize = resolvedStickerImages[sticker.relativePath]?.size
                    ?? NSSize(width: 1, height: 1)
                let height = width * max(sourceSize.height, 1) / max(sourceSize.width, 1)
                let dx = point.x - canvasSize.width * (sticker.position.x + sticker.offset.x)
                let dy = point.y - canvasSize.height * (sticker.position.y + sticker.offset.y)
                let cosine = CGFloat(cos(sticker.rotationRadians))
                let sine = CGFloat(sin(sticker.rotationRadians))
                let localX = dx * cosine + dy * sine
                let localY = -dx * sine + dy * cosine
                return abs(localX) <= width / 2 && abs(localY) <= height / 2
            }
            .sorted { $0.layerIndex > $1.layerIndex }
            .map(\.id)
    }

    func selectSticker(at point: CGPoint, scene: FrameScene, canvasSize: CGSize) {
        let hits = stickerIDs(at: point, scene: scene, canvasSize: canvasSize)
        guard let top = hits.first else { return }
        let next: UUID
        if case let .sticker(previous) = overlayPressPreviousSelection,
           let index = hits.firstIndex(of: previous) {
            next = hits[(index + 1) % hits.count]
        } else {
            next = top
        }
        editorStore.selection = .sticker(next)
    }

    func mosaicSelectionQuad(
        clip: MosaicClip,
        screen: FrameScreenScene
    ) -> ProjectedScreenQuad? {
        let crop = screen.sourceCrop.clamped()
        let source = clip.sourceRect.clamped()
        let visibleX0 = max(source.x, crop.x)
        let visibleY0 = max(source.y, crop.y)
        let visibleX1 = min(source.x + source.width, crop.x + crop.width)
        let visibleY1 = min(source.y + source.height, crop.y + crop.height)
        guard visibleX1 > visibleX0, visibleY1 > visibleY0 else { return nil }
        let localX0 = (visibleX0 - crop.x) / crop.width
        let localY0 = (visibleY0 - crop.y) / crop.height
        let localX1 = (visibleX1 - crop.x) / crop.width
        let localY1 = (visibleY1 - crop.y) / crop.height
        let content = screen.finalRect
        let authored = [
            CompositionPoint(x: content.x + content.width * localX0, y: content.y + content.height * localY0),
            CompositionPoint(x: content.x + content.width * localX1, y: content.y + content.height * localY0),
            CompositionPoint(x: content.x + content.width * localX1, y: content.y + content.height * localY1),
            CompositionPoint(x: content.x + content.width * localX0, y: content.y + content.height * localY1),
        ]
        let projectionRect = screen.projectionRect
        guard let projector = screen.projectedQuad.projector(from: projectionRect) else { return nil }
        let projected = authored.compactMap { projector.project($0) }
        guard projected.count == 4 else { return nil }
        return ProjectedScreenQuad(
            topLeft: projected[0],
            topRight: projected[1],
            bottomRight: projected[2],
            bottomLeft: projected[3]
        )
    }

    func overlayMoveGesture(
        selection: EditorSelection,
        canvasSize: CGSize,
        elementSize: CGSize? = nil,
        onClick: ((CGPoint) -> Void)? = nil
    ) -> some Gesture {
        DragGesture(
            minimumDistance: 0,
            coordinateSpace: .named(Self.stickerTargetCoordinateSpace)
        )
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if overlayDragSelection != selection {
                    onCanvasFocused()
                    overlayPressPreviousSelection = editorStore.selection
                    overlayDragSelection = selection
                    overlayDragOrigin = overlayPosition(
                        for: selection,
                        in: editorStore.project
                    )
                    editorStore.beginInteraction(
                        tool: .select,
                        selection: selection
                    )
                }
                guard let origin = overlayDragOrigin else { return }
                let rawPosition = NormalizedPoint(
                    x: origin.x + value.translation.width / max(canvasSize.width, 1),
                    y: origin.y + value.translation.height / max(canvasSize.height, 1)
                )
                editorStore.updateInteraction { project in
                    switch selection {
                    case let .sticker(id):
                        guard let index = project.timeline.stickerClips.firstIndex(
                            where: { $0.id == id }
                        ) else { return }
                        let size = elementSize ?? .zero
                        let normalizedSize = CGSize(
                            width: size.width / max(canvasSize.width, 1),
                            height: size.height / max(canvasSize.height, 1)
                        )
                        let snapped = snappedOverlayCenter(
                            rawPosition,
                            normalizedSize: normalizedSize,
                            canvasSize: canvasSize
                        )
                        canvasSnapGuideX = snapped.guideX
                        canvasSnapGuideY = snapped.guideY
                        project.timeline.stickerClips[index].position = snapped.point
                    case let .videoClip(id):
                        guard let index = project.timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
                        let size = elementSize ?? .zero
                        let snapped = snappedOverlayCenter(
                            rawPosition,
                            normalizedSize: CGSize(width: size.width / max(canvasSize.width, 1),
                                                   height: size.height / max(canvasSize.height, 1)),
                            canvasSize: canvasSize
                        )
                        canvasSnapGuideX = snapped.guideX
                        canvasSnapGuideY = snapped.guideY
                        project.timeline.videoClips[index].position = snapped.point
                    case let .animation(id):
                        guard let index = project.timeline.animationClips.firstIndex(
                            where: { $0.id == id }
                        ) else { return }
                        let size = elementSize ?? .zero
                        let snapped = snappedOverlayCenter(
                            rawPosition,
                            normalizedSize: CGSize(
                                width: size.width / max(canvasSize.width, 1),
                                height: size.height / max(canvasSize.height, 1)
                            ),
                            canvasSize: canvasSize
                        )
                        canvasSnapGuideX = snapped.guideX
                        canvasSnapGuideY = snapped.guideY
                        project.timeline.animationClips[index].position = snapped.point
                    default:
                        break
                    }
                }
            }
}
            .onEnded { value in
                EditorDragFrameCoalescer.shared.flush()
                defer {
                    overlayDragOrigin = nil
                    overlayDragSelection = nil
                    overlayPressPreviousSelection = nil
                    canvasSnapGuideX = nil
                    canvasSnapGuideY = nil
                }
                let isClick = hypot(value.translation.width, value.translation.height) < 3
                do {
                    if isClick {
                        editorStore.cancelInteraction()
                    } else {
                        _ = try editorStore.commitInteraction(actionName: "移动叠加内容")
                    }
                } catch {
                    editorStore.cancelInteraction()
                    onError(error.localizedDescription)
                }
                if isClick { onClick?(value.startLocation) }
            }
    }

    func overlayPosition(
        for selection: EditorSelection,
        in project: RecorderProject
    ) -> NormalizedPoint? {
        switch selection {
        case let .sticker(id):
            return project.timeline.stickerClips.first { $0.id == id }?.position
        case let .animation(id):
            return project.timeline.animationClips.first { $0.id == id }?.position
        case let .videoClip(id):
            return project.timeline.videoClips.first { $0.id == id }?.position
        default:
            return nil
        }
    }

    func mosaicSelectionGesture(
        clip: MosaicClip,
        quad: ProjectedScreenQuad,
        selected: Bool,
        screen: FrameScreenScene
    ) -> some Gesture {
        let selection = EditorSelection.mosaic(clip.id)
        return DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if mosaicDragOrigin == nil && mosaicResizeOrigin == nil {
                    guard let origin = editorStore.project.timeline.mosaicClips
                        .first(where: { $0.id == clip.id })?.sourceRect else { return }
                    onCanvasFocused()
                    if selected, let corner = mosaicCorner(
                        at: value.startLocation, in: quad
                    ) {
                        mosaicResizeOrigin = origin
                        mosaicResizeCorner = corner
                        overlayResizeSelection = selection
                    } else {
                        mosaicDragOrigin = origin
                    }
                    editorStore.beginInteraction(tool: .select, selection: selection)
                }

                let delta = mosaicSourceDelta(
                    translation: value.translation,
                    screen: screen
                )
                if let corner = mosaicResizeCorner,
                   let origin = mosaicResizeOrigin {
                    var left = origin.x
                    var top = origin.y
                    var right = origin.x + origin.width
                    var bottom = origin.y + origin.height
                    if corner == .topLeft || corner == .bottomLeft {
                        left = min(max(left + delta.x, 0), right - 0.02)
                    } else {
                        right = max(min(right + delta.x, 1), left + 0.02)
                    }
                    if corner == .topLeft || corner == .topRight {
                        top = min(max(top + delta.y, 0), bottom - 0.02)
                    } else {
                        bottom = max(min(bottom + delta.y, 1), top + 0.02)
                    }
                    let snapped = snappedMosaicResize(
                        NormalizedOverlayRect(
                            x: left,
                            y: top,
                            width: right - left,
                            height: bottom - top
                        ),
                        corner: corner,
                        thresholds: mosaicSnapThresholds(screen: screen)
                    )
                    updateMosaicDragPreview(clipID: clip.id, snapped: snapped)
                } else if let origin = mosaicDragOrigin {
                    let proposed = NormalizedOverlayRect(
                        x: origin.x + delta.x,
                        y: origin.y + delta.y,
                        width: origin.width,
                        height: origin.height
                    ).clamped()
                    let thresholds = mosaicSnapThresholds(screen: screen)
                    let snapped = snappedMosaicRect(
                        proposed,
                        thresholdX: thresholds.x,
                        thresholdY: thresholds.y
                    )
                    updateMosaicDragPreview(clipID: clip.id, snapped: snapped)
                }
            }
}
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                let didResize = mosaicResizeOrigin != nil
                let didMove = mosaicDragOrigin != nil
                defer {
                    mosaicDragOrigin = nil
                    mosaicResizeOrigin = nil
                    mosaicResizeCorner = nil
                    overlayResizeSelection = nil
                    canvasSnapGuideX = nil
                    canvasSnapGuideY = nil
                }
                guard didResize || didMove else { return }
                do {
                    _ = try editorStore.commitInteraction(
                        actionName: didResize ? "调整打码大小" : "移动打码区域"
                    )
                } catch {
                    editorStore.cancelInteraction()
                    onError(error.localizedDescription)
                }
            }
    }

    func updateMosaicDragPreview(
        clipID: UUID,
        snapped: (rect: NormalizedOverlayRect, guideX: Double?, guideY: Double?)
    ) {
        if canvasSnapGuideX != snapped.guideX { canvasSnapGuideX = snapped.guideX }
        if canvasSnapGuideY != snapped.guideY { canvasSnapGuideY = snapped.guideY }
        guard let currentRect = editorStore.previewProject.timeline
            .mosaicClips.first(where: { $0.id == clipID })?.sourceRect,
              currentRect != snapped.rect else { return }
        editorStore.updateInteraction { project in
            guard let index = project.timeline.mosaicClips.firstIndex(
                where: { $0.id == clipID }
            ) else { return }
            project.timeline.mosaicClips[index].sourceRect = snapped.rect
        }
    }

    func mosaicCorner(
        at location: CGPoint,
        in quad: ProjectedScreenQuad
    ) -> OverlayResizeCorner? {
        OverlayResizeCorner.allCases
            .compactMap { corner -> (OverlayResizeCorner, CGFloat)? in
                let point = mosaicCornerPoint(corner, in: quad)
                let dx = location.x - point.x
                let dy = location.y - point.y
                guard abs(dx) <= 15, abs(dy) <= 15 else { return nil }
                return (corner, dx * dx + dy * dy)
            }
            .min(by: { $0.1 < $1.1 })?.0
    }

    func stickerResizeGesture(
        id: UUID,
        center: CGPoint,
        handle: CGPoint
    ) -> some Gesture {
        let selection = EditorSelection.sticker(id)
        return DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if stickerResizeOrigin == nil {
                    onCanvasFocused()
                    guard let width = editorStore.project.timeline.stickerClips
                        .first(where: { $0.id == id })?.width else { return }
                    stickerResizeOrigin = StickerResizeGestureOrigin(
                        id: id,
                        width: width,
                        center: center,
                        handle: handle,
                        handleRadius: max(hypot(
                            handle.x - center.x,
                            handle.y - center.y
                        ), 1)
                    )
                    overlayResizeSelection = selection
                    editorStore.beginInteraction(tool: .select, selection: selection)
                }
                guard overlayResizeSelection == selection,
                      let origin = stickerResizeOrigin,
                      origin.id == id else { return }
                let pointer = CGPoint(
                    x: origin.handle.x + value.translation.width,
                    y: origin.handle.y + value.translation.height
                )
                let radius = hypot(
                    pointer.x - origin.center.x,
                    pointer.y - origin.center.y
                )
                let width = min(max(
                    origin.width * Double(radius / origin.handleRadius),
                    0.03
                ), 1.5)
                editorStore.updateInteraction { project in
                    guard let index = project.timeline.stickerClips.firstIndex(
                        where: { $0.id == id }
                    ) else { return }
                    project.timeline.stickerClips[index].width = width
                }
            }
}
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                defer {
                    stickerResizeOrigin = nil
                    overlayResizeSelection = nil
                }
                do {
                    _ = try editorStore.commitInteraction(actionName: "调整贴图大小")
                } catch {
                    editorStore.cancelInteraction()
                    onError(error.localizedDescription)
                }
            }
    }

    func stickerRotationGesture(
        id: UUID,
        center: CGPoint,
        handle: CGPoint
    ) -> some Gesture {
        let selection = EditorSelection.sticker(id)
        return DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if stickerRotationOrigin == nil {
                    onCanvasFocused()
                    guard let degrees = editorStore.project.timeline.stickerClips
                        .first(where: { $0.id == id })?.rotationDegrees else {
                        return
                    }
                    stickerRotationOrigin = StickerRotationGestureOrigin(
                        id: id,
                        rotationDegrees: degrees,
                        center: center,
                        handle: handle,
                        handleAngle: atan2(
                            handle.y - center.y,
                            handle.x - center.x
                        )
                    )
                    editorStore.beginInteraction(tool: .select, selection: selection)
                }
                guard let origin = stickerRotationOrigin,
                      origin.id == id else { return }
                let pointer = CGPoint(
                    x: origin.handle.x + value.translation.width,
                    y: origin.handle.y + value.translation.height
                )
                let pointerAngle = atan2(
                    pointer.y - origin.center.y,
                    pointer.x - origin.center.x
                )
                let angleDelta = normalizedStickerRotationRadians(
                    pointerAngle - origin.handleAngle
                )
                let proposed = origin.rotationDegrees + angleDelta * 180 / .pi
                let degrees = snappedStickerRotationDegrees(proposed)
                editorStore.updateInteraction { project in
                    guard let index = project.timeline.stickerClips.firstIndex(
                        where: { $0.id == id }
                    ) else { return }
                    project.timeline.stickerClips[index].rotationDegrees = degrees
                }
            }
}
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                defer { stickerRotationOrigin = nil }
                do {
                    _ = try editorStore.commitInteraction(actionName: "旋转贴图")
                } catch {
                    editorStore.cancelInteraction()
                    onError(error.localizedDescription)
                }
            }
    }

    func normalizedStickerRotationRadians(_ radians: Double) -> Double {
        var value = radians.truncatingRemainder(dividingBy: 2 * .pi)
        if value > .pi { value -= 2 * .pi }
        if value < -.pi { value += 2 * .pi }
        return value
    }

    func snappedStickerRotationDegrees(_ proposed: Double) -> Double {
        var normalized = proposed.truncatingRemainder(dividingBy: 360)
        if normalized > 180 { normalized -= 360 }
        if normalized < -180 { normalized += 360 }
        let anchors = [-180.0, -90, 0, 90, 180]
        if let nearest = anchors.min(by: {
            abs(normalized - $0) < abs(normalized - $1)
        }), abs(normalized - nearest) <= 3 {
            return nearest
        }
        return normalized
    }

    func mosaicSourceDelta(
        translation: CGSize,
        screen: FrameScreenScene
    ) -> NormalizedPoint {
        let quad = screen.projectedQuad
        let ux = quad.topRight.x - quad.topLeft.x
        let uy = quad.topRight.y - quad.topLeft.y
        let vx = quad.bottomLeft.x - quad.topLeft.x
        let vy = quad.bottomLeft.y - quad.topLeft.y
        let determinant = ux * vy - uy * vx
        guard abs(determinant) > 0.000_1 else {
            return NormalizedPoint(x: 0, y: 0)
        }
        let dx = Double(translation.width)
        let dy = Double(translation.height)
        let localX = (dx * vy - dy * vx) / determinant
        let localY = (dy * ux - dx * uy) / determinant
        let crop = screen.sourceCrop.clamped()
        return NormalizedPoint(
            x: localX * crop.width,
            y: localY * crop.height
        )
    }

    func snappedOverlayCenter(
        _ proposed: NormalizedPoint,
        normalizedSize: CGSize,
        canvasSize: CGSize
    ) -> (point: NormalizedPoint, guideX: Double?, guideY: Double?) {
        let halfWidth = Double(normalizedSize.width) / 2
        let halfHeight = Double(normalizedSize.height) / 2
        func snapAxis(
            _ value: Double,
            half: Double,
            threshold: Double
        ) -> (Double, Double?) {
            let candidates = [
                (0.5, 0.5),
                (half, 0),
                (1 - half, 1),
            ]
            for (target, guide) in candidates where abs(value - target) <= threshold {
                return (target, guide)
            }
            return (min(max(value, half), 1 - half), nil)
        }
        let x = snapAxis(
            proposed.x,
            half: halfWidth,
            threshold: CanvasSnapMath.normalizedThreshold(along: canvasSize.width)
        )
        let y = snapAxis(
            proposed.y,
            half: halfHeight,
            threshold: CanvasSnapMath.normalizedThreshold(along: canvasSize.height)
        )
        return (NormalizedPoint(x: x.0, y: y.0), x.1, y.1)
    }

    func snappedMosaicRect(
        _ proposed: NormalizedOverlayRect,
        thresholdX: Double,
        thresholdY: Double
    ) -> (rect: NormalizedOverlayRect, guideX: Double?, guideY: Double?) {
        var rect = proposed.clamped()
        var guideX: Double?
        var guideY: Double?
        let centerX = rect.x + rect.width / 2
        if abs(centerX - 0.5) <= thresholdX {
            rect.x += 0.5 - centerX
            guideX = 0.5
        } else if abs(rect.x) <= thresholdX {
            rect.x = 0
            guideX = 0
        } else if abs(rect.x + rect.width - 1) <= thresholdX {
            rect.x = 1 - rect.width
            guideX = 1
        }
        let centerY = rect.y + rect.height / 2
        if abs(centerY - 0.5) <= thresholdY {
            rect.y += 0.5 - centerY
            guideY = 0.5
        } else if abs(rect.y) <= thresholdY {
            rect.y = 0
            guideY = 0
        } else if abs(rect.y + rect.height - 1) <= thresholdY {
            rect.y = 1 - rect.height
            guideY = 1
        }
        return (rect.clamped(), guideX, guideY)
    }

    func snappedMosaicResize(
        _ proposed: NormalizedOverlayRect,
        corner: OverlayResizeCorner,
        thresholds: (x: Double, y: Double)
    ) -> (rect: NormalizedOverlayRect, guideX: Double?, guideY: Double?) {
        var left = proposed.x
        var top = proposed.y
        var right = proposed.x + proposed.width
        var bottom = proposed.y + proposed.height
        var guideX: Double?
        var guideY: Double?
        let xEdge = corner == .topLeft || corner == .bottomLeft ? left : right
        let yEdge = corner == .topLeft || corner == .topRight ? top : bottom
        if let anchor = [0.0, 0.5, 1.0].first(
            where: { abs(xEdge - $0) <= thresholds.x }
        ) {
            if corner == .topLeft || corner == .bottomLeft { left = anchor } else { right = anchor }
            guideX = anchor
        }
        if let anchor = [0.0, 0.5, 1.0].first(
            where: { abs(yEdge - $0) <= thresholds.y }
        ) {
            if corner == .topLeft || corner == .topRight { top = anchor } else { bottom = anchor }
            guideY = anchor
        }
        if right - left < 0.02 {
            if corner == .topLeft || corner == .bottomLeft { left = right - 0.02 } else { right = left + 0.02 }
        }
        if bottom - top < 0.02 {
            if corner == .topLeft || corner == .topRight { top = bottom - 0.02 } else { bottom = top + 0.02 }
        }
        return (
            NormalizedOverlayRect(
                x: left,
                y: top,
                width: right - left,
                height: bottom - top
            ).clamped(),
            guideX,
            guideY
        )
    }

    func mosaicSnapThresholds(
        screen: FrameScreenScene
    ) -> (x: Double, y: Double) {
        let quad = screen.projectedQuad
        let horizontalTravel = hypot(
            quad.topRight.x - quad.topLeft.x,
            quad.topRight.y - quad.topLeft.y
        ) / max(screen.sourceCrop.width, 0.001)
        let verticalTravel = hypot(
            quad.bottomLeft.x - quad.topLeft.x,
            quad.bottomLeft.y - quad.topLeft.y
        ) / max(screen.sourceCrop.height, 0.001)
        return (
            CanvasSnapMath.normalizedThreshold(
                along: horizontalTravel,
                limits: 0.003...0.04
            ),
            CanvasSnapMath.normalizedThreshold(
                along: verticalTravel,
                limits: 0.003...0.04
            )
        )
    }

    func stickerHandlePoint(
        _ corner: OverlayResizeCorner,
        center: CGPoint,
        size: CGSize,
        rotation: Double
    ) -> CGPoint {
        let dx = CGFloat(corner.xSign) * size.width / 2
        let dy = CGFloat(corner.ySign) * size.height / 2
        let cosine = CGFloat(cos(rotation))
        let sine = CGFloat(sin(rotation))
        return CGPoint(
            x: center.x + dx * cosine - dy * sine,
            y: center.y + dx * sine + dy * cosine
        )
    }

    func stickerRotationHandleGeometry(
        center: CGPoint,
        size: CGSize,
        rotation: Double,
        canvasSize: CGSize
    ) -> StickerRotationHandleGeometry {
        let cosine = CGFloat(cos(rotation))
        let sine = CGFloat(sin(rotation))
        func geometry(
            direction: CGFloat,
            stemLength: CGFloat = 20
        ) -> StickerRotationHandleGeometry {
            let anchorDistance = direction * size.height / 2
            let handleDistance = anchorDistance + direction * stemLength
            func point(distance: CGFloat) -> CGPoint {
                CGPoint(
                    x: center.x - distance * sine,
                    y: center.y + distance * cosine
                )
            }
            return StickerRotationHandleGeometry(
                anchor: point(distance: anchorDistance),
                handle: point(distance: handleDistance)
            )
        }

        let top = geometry(direction: -1)
        let bottom = geometry(direction: 1)
        let safeCanvas = CGRect(origin: .zero, size: canvasSize)
            .insetBy(dx: 18, dy: 18)
        if safeCanvas.contains(top.handle) {
            return top
        }

        // Keep the handle above the sticker when a shorter stem fits. Moving it
        // below in a compact canvas can put it underneath the quick editor.
        if safeCanvas.contains(top.anchor) {
            let direction = CGPoint(x: sine, y: -cosine)
            var availableLength = CGFloat.infinity
            if direction.x > 0 {
                availableLength = min(availableLength, (safeCanvas.maxX - top.anchor.x) / direction.x)
            } else if direction.x < 0 {
                availableLength = min(availableLength, (safeCanvas.minX - top.anchor.x) / direction.x)
            }
            if direction.y > 0 {
                availableLength = min(availableLength, (safeCanvas.maxY - top.anchor.y) / direction.y)
            } else if direction.y < 0 {
                availableLength = min(availableLength, (safeCanvas.minY - top.anchor.y) / direction.y)
            }
            let stemLength = min(20, availableLength)
            if stemLength >= 12 {
                return geometry(direction: -1, stemLength: stemLength)
            }
        }
        if !safeCanvas.contains(bottom.handle) {
            return top
        }
        return bottom
    }

}

/// The rotate handle: the corner dots' white face and accent hairline, as a
/// circle so it reads as "turn" rather than "resize". Fixed size, so the
/// grabbed point stays under the pointer; hover and drag fill it.
struct EditorCanvasRotationDot: View {
    private let color = EditorTheme.selectionTint
    var active = false
    @State private var hovered = false

    var body: some View {
        Circle()
            .fill(active || hovered ? color : .white)
            .overlay(Circle().strokeBorder(active || hovered ? .white : color, lineWidth: 1.5))
            .frame(width: 10, height: 10)
            .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
            .animation(SpringMotion.micro, value: hovered)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .editorCursor(.openHand)
    }
}

extension FrameScene {
    /// Keep the camera hit surface at its composited depth, including an inset
    /// between its host video and graphics on higher tracks.
    var cameraHitLayer: Double {
        if let id = camera?.insetVideoID ?? camera?.coveringVideoID, let host = videos.first(where: { $0.id == id }) {
            return Double(host.layerIndex) * 4 + (cameraBeforeVisualOverlays ? -0.5 : 0.5)
        }
        if let host = animations.last(where: \.hostsCamera) {
            // The template has a transparent camera aperture. Inside that
            // silhouette the camera must receive the click even for an underlay.
            return Double(host.layerIndex) * 4 + 2.25
        }
        return cameraBeforeVisualOverlays ? -Double.greatestFiniteMagnitude : Double.greatestFiniteMagnitude / 2
    }
}
