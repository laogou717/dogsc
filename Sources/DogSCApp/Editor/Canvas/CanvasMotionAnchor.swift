import RecorderCore
import SwiftUI

enum CanvasMotionAnchor {
    case zoom(ZoomAnimationClip)
    case screen(ScreenMotionClip)

    var selection: EditorSelection {
        switch self {
        case let .zoom(clip): .zoom(clip.id)
        case let .screen(clip): .screenMotion(clip.id)
        }
    }

    var isZoom: Bool {
        if case .zoom = self { return true }
        return false
    }

    var isAutomatic: Bool {
        switch self {
        case let .zoom(clip): clip.origin == .automatic
        case let .screen(clip): clip.origin == .automatic
        }
    }

    func value(in screen: FrameScreenScene) -> NormalizedPoint {
        switch self {
        case let .zoom(clip): clip.origin == .automatic ? screen.zoomFocus : clip.focus
        case .screen: screen.projectionAnchor
        }
    }

    func position(in screen: FrameScreenScene, value: NormalizedPoint) -> CompositionPoint {
        if isZoom {
            let local = screen.contentPoint(forSource: value)
            let content = screen.sourceContentRect
            let raw = CompositionPoint(x: content.x + local.x * content.width,
                                       y: content.y + local.y * content.height)
            return screen.projectedQuad.project(raw, from: screen.projectionRect) ?? raw
        }
        // The pivot of the 3D rotation is invariant under its own projection.
        let rect = screen.finalRect
        return CompositionPoint(x: rect.x + rect.width * screen.projectionAnchor.x,
                                y: rect.y + rect.height * screen.projectionAnchor.y)
    }

    func set(_ point: NormalizedPoint, reference: NormalizedPoint?, in project: inout RecorderProject) {
        switch self {
        case let .zoom(clip):
            guard let i = project.zoomAnimations.firstIndex(where: { $0.id == clip.id }) else { return }
            project.zoomAnimations[i].origin = .manual
            project.zoomAnimations[i].focus = point.constrained(to: ZoomViewportTransform.focusEdgeInset)
        case let .screen(clip):
            guard let i = project.timeline.screenMotionClips.firstIndex(where: { $0.id == clip.id }) else { return }
            project.timeline.screenMotionClips[i].positionAnchor(point, trackingAt: reference)
        }
    }
}

/// A source focus and its handle need not have the same normalized position.
/// Keep the actual point grabbed on the monitor across the transition to the
/// editing pose. Re-projecting the handle on each tick would also move it in
/// response to the pan we just authored.
struct CanvasMotionAnchorDrag {
    /// Once a full-bleed zoom reaches a canvas edge, the picture can no
    /// longer pan. In this band a point moves at the magnified pixel scale.
    struct CoveredZoom {
        let crop: NormalizedCrop
        let picture: CGSize

        func focus(at point: CompositionPoint, on canvas: CGSize, target: CompositionPoint,
                   proposed: NormalizedPoint, translation: CGSize) -> NormalizedPoint {
            // The cursor crossing the framing boundary determines when the
            // picture pins, even if the old source point is still outside it.
            func axis(_ target: Double, origin: Double, span: Double, pixel: Double,
                      length: Double, magnified: Double) -> Double? {
                let local = (target - origin) / span
                let inset = ZoomViewportTransform.framingTargetInset
                if local < inset { return origin + span * max(0, pixel / magnified) }
                if local > 1 - inset { return origin + span * min(1, 1 - (length - pixel) / magnified) }
                return nil
            }
            var result = proposed
            if translation.width != 0, let x = axis(target.x, origin: crop.x, span: crop.width, pixel: point.x,
                                                    length: canvas.width, magnified: picture.width) { result.x = x }
            if translation.height != 0, let y = axis(target.y, origin: crop.y, span: crop.height, pixel: point.y,
                                                     length: canvas.height, magnified: picture.height) { result.y = y }
            return result
        }
    }

    let selection: EditorSelection
    let interactionID: UUID
    let reference: NormalizedPoint?
    let start: CGPoint
    let manualFocus: NormalizedPoint?
    let mapper: ProjectedScreenPointMapper
    let coveredZoom: CoveredZoom?
    var handle: CGPoint
    // Drag in displayed axes, then convert once to the original source.
    var orientedScreen: FrameScreenScene?
    private(set) var lastTranslation: CGSize?

    static func visible(_ point: CompositionPoint, in canvas: CGSize) -> CGPoint {
        CGPoint(x: min(max(point.x, 14), max(canvas.width - 14, 14)),
                y: min(max(point.y, 14), max(canvas.height - 14, 14)))
    }

    mutating func move(by translation: CGSize, canvas: CGSize)
        -> (point: NormalizedPoint, guideX: Double?, guideY: Double?)? {
        let pointer = CompositionPoint(x: start.x + translation.width, y: start.y + translation.height)
        guard let from = mapper.unproject(.init(x: start.x, y: start.y)),
              let to = mapper.unproject(pointer) else { return nil }

        // A focus near an edge may already have been pulled inward for
        // readability. Don't change the untouched axis, or jump to a different
        // source point on the first small movement. Take up the offset as the
        // pointer travels back into the freely movable part of the image.
        func adjusted(_ value: Double, from: Double, initial: Double?) -> Double {
            guard let initial else { return value }
            let bias = initial - from
            let delta = value - from
            guard abs(bias) > 1e-8 else { return value }
            let distance = delta * bias <= 0 ? abs(bias) : (delta < 0 ? from : 1 - from)
            let remaining = max(0, 1 - abs(delta) / max(distance, 1e-8))
            return value + bias * remaining
        }
        var point = NormalizedPoint(x: adjusted(to.x, from: from.x, initial: manualFocus?.x),
                                    y: adjusted(to.y, from: from.y, initial: manualFocus?.y)).constrained(to: 0)
        if let coveredZoom {
            point = coveredZoom.focus(at: pointer, on: canvas, target: to, proposed: point, translation: translation)
        }
        var displayed = pointer
        var guideX: Double?, guideY: Double?
        if let center = mapper.project(.init(x: 0.5, y: 0.5)) {
            if translation.width != 0, abs(pointer.x - center.x) <= CanvasSnapMath.targetPixelDistance {
                point.x = 0.5
                displayed.x = center.x
                guideX = center.x / canvas.width
            }
            if translation.height != 0, abs(pointer.y - center.y) <= CanvasSnapMath.targetPixelDistance {
                point.y = 0.5
                displayed.y = center.y
                guideY = center.y / canvas.height
            }
        }
        handle = Self.visible(displayed, in: canvas)
        lastTranslation = translation
        return (orientedScreen?.sourcePoint(forContent: point) ?? point, guideX, guideY)
    }
}

extension CanvasPreview {
    // Keep the original interaction ID until mouse-up even after Esc. A late
    // event from this drag must not start another edit or commit a replacement.
    var activeAnchorDrag: CanvasMotionAnchorDrag? {
        guard let drag = motionAnchorDrag, editorStore.interaction?.id == drag.interactionID else { return nil }
        return drag
    }

    private func trackingReference(_ anchor: CanvasMotionAnchor, at time: TimeInterval) -> NormalizedPoint? {
        guard case let .screen(clip) = anchor, clip.origin == .automatic else { return nil }
        return mediaSession.trackingReference(for: clip, at: time, in: project)
    }

    /// Measure from the pose under the pointer, before the editor switches
    /// to the settled preview. The grabbed point stays in monitor coordinates.
    private func beginAnchorDrag(_ anchor: CanvasMotionAnchor, scene: FrameScreenScene,
                                 start: CGPoint, canvas: CGSize) -> CanvasMotionAnchorDrag? {
        let time = playbackController.outputTime
        let reference = trackingReference(anchor, at: time)
        let oriented = anchor.isZoom && scene.mediaTransform != nil ? scene : nil
        let crop = anchor.isZoom && oriented == nil ? scene.sourceCrop.clamped() : .full
        let sourceRect = CompositionRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        let base = scene.baseRect
        let spatial = ScreenMotionTrack(project.timeline.screenMotionClips).activeClip(at: time) != nil
        let mapper: ProjectedScreenPointMapper?
        var covered: CanvasMotionAnchorDrag.CoveredZoom?
        if case let .zoom(clip) = anchor, scene.decoration == .none, scene.opening == nil,
           scene.sourceContentRect == scene.finalRect, !spatial,
           time >= clip.startTime, time < clip.endTime,
           abs(scene.finalRect.width - base.width * clip.scale) < 0.0001 {
            // A settled, flat recording needs no scene evaluation at press.
            mapper = ScreenProjection.project(rect: base, rotationX: 0, rotationY: 0,
                rotationZ: 0, perspective: 0).projector(from: sourceRect)
            let tolerance = max(canvas.width, canvas.height) * 1e-9
            if base.x <= tolerance, base.y <= tolerance, base.x + base.width >= canvas.width - tolerance,
               base.y + base.height >= canvas.height - tolerance, clip.scale > 1 {
                covered = .init(crop: crop, picture: CGSize(width: scene.finalRect.width, height: scene.finalRect.height))
            }
        } else {
            mapper = anchorMapper(anchor, time: time, canvas: canvas, crop: crop, reference: reference,
                                  tilted: anchor.isZoom && (spatial || scene.opening != nil), oriented: oriented)
                ?? scene.projectedQuad.projector(from: sourceRect)
        }
        guard let mapper, mapper.unproject(.init(x: start.x, y: start.y)) != nil else { return nil }
        editorStore.beginInteraction(tool: anchor.isZoom ? .editZoom : .editScreenMotion, selection: anchor.selection)
        guard let id = editorStore.interaction?.id else { return nil }
        // In continuous follow the on-screen point may be centred even when
        // the recorded pointer is far to one side. Its old source coordinate
        // is not a grab offset in the new, manually framed shot.
        let manualFocus: NormalizedPoint? = anchor.isZoom && !anchor.isAutomatic
            ? oriented?.contentPoint(forSource: anchor.value(in: scene)) ?? anchor.value(in: scene) : nil
        return CanvasMotionAnchorDrag(selection: anchor.selection, interactionID: id, reference: reference,
            start: start, manualFocus: manualFocus, mapper: mapper, coveredZoom: covered, handle: start,
            orientedScreen: oriented)
    }

    /// A 3D pivot travels inside the decorated card. A zoom focus travels
    /// across the crop, with the outer bands subject to optical framing.
    /// Use its unclamped interior for the inverse mapping.
    private func anchorMapper(_ anchor: CanvasMotionAnchor, time: Double, canvas: CGSize,
                              crop: NormalizedCrop, reference: NormalizedPoint?, tilted: Bool,
                              oriented: FrameScreenScene?) -> ProjectedScreenPointMapper? {
        let original = project
        let sourceID = mediaSession.sourceID(at: time)
        let source = sourceID.flatMap { mediaSession.sourceDisplaySize(for: $0) } ?? mediaSession.primarySourceDisplaySize
        let inset = anchor.isZoom ? ZoomViewportTransform.framingTargetInset : 0
        let range = CompositionRect(x: crop.x + crop.width * inset, y: crop.y + crop.height * inset,
                                    width: crop.width * (1 - 2 * inset), height: crop.height * (1 - 2 * inset))

        // Geometry only, once per press. No media reads, render plans or
        // changes to the draft while determining the range of the control.
        func sample(_ x: Double, _ y: Double) -> CompositionPoint {
            var draft = original
            let local = NormalizedPoint(x: x, y: y)
            let value = oriented?.sourcePoint(forContent: local) ?? local
            anchor.set(value, reference: reference, in: &draft)
            let screen = FrameSceneEvaluator.scene(project: draft, time: time,
                outputDuration: mediaSession.outputDuration, canvasSize: .init(width: canvas.width, height: canvas.height),
                sourceAspectRatio: source.width / max(source.height, 1), pointerTrack: mediaSession.mediaPlan?.pointer,
                recordingSourceID: sourceID, recordingMatches: mediaSession.mediaPlan?.recordingMatches ?? [:],
                layoutAspectRatio: previewAspectRatio, bypassScreenEffects: editorStore.comparesScreenEffects).screen
            return anchor.position(in: screen, value: value)
        }
        let right = range.x + range.width, bottom = range.y + range.height
        let a = sample(range.x, range.y)
        let b = sample(right, bottom)
        let quad = ProjectedScreenQuad(topLeft: a,
            topRight: tilted ? sample(right, range.y) : .init(x: b.x, y: a.y),
            bottomRight: b, bottomLeft: tilted ? sample(range.x, bottom) : .init(x: a.x, y: b.y))
        guard let mapper = quad.projector(from: range), mapper.unproject(a) != nil else { return nil }
        return mapper
    }

    private func anchorGesture(_ anchor: CanvasMotionAnchor, scene: FrameScreenScene,
                               start: CGPoint, canvas: CGSize) -> some Gesture {
        func move(_ translation: CGSize) {
            guard let id = activeAnchorDrag?.interactionID else { return }
            EditorDragFrameCoalescer.shared.submit {
                guard var drag = activeAnchorDrag, drag.interactionID == id,
                      drag.selection == anchor.selection, drag.lastTranslation != translation,
                      let result = drag.move(by: translation, canvas: canvas) else { return }
                motionAnchorDrag = drag
                canvasSnapGuideX = result.guideX
                canvasSnapGuideY = result.guideY
                editorStore.updateInteraction { project in
                    anchor.set(result.point, reference: drag.reference, in: &project)
                }
            }
        }
        return DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($motionAnchorHeld) { _, held, _ in held = true }
            .onChanged { value in
                guard editorStore.selection == anchor.selection else { return }
                if motionAnchorDrag == nil {
                    motionAnchorDrag = beginAnchorDrag(anchor, scene: scene, start: start, canvas: canvas)
                }
                move(value.translation)
            }
            .onEnded { value in
                guard motionAnchorDrag?.selection == anchor.selection else { return }
                // Mouse-up can carry the last few pixels. Replace any pending
                // move from this gesture before committing the single edit.
                move(value.translation)
                EditorDragFrameCoalescer.shared.flush()
                if activeAnchorDrag != nil {
                    commitCanvasInteraction(actionName: anchor.isZoom ? "调整缩放焦点" : "调整屏幕 3D 锚点")
                }
                motionAnchorDrag = nil
                canvasSnapGuideX = nil
                canvasSnapGuideY = nil
            }
    }

    func motionAnchorGizmo(_ anchor: CanvasMotionAnchor, scene: FrameScreenScene, canvasSize: CGSize) -> some View {
        let drag = activeAnchorDrag?.selection == anchor.selection ? activeAnchorDrag : nil
        let position = anchor.position(in: scene, value: anchor.value(in: scene))
        let anchorPoint = drag?.handle ?? CanvasMotionAnchorDrag.visible(position, in: canvasSize)
        let isDraggingAnchor = drag != nil
        let active = isDraggingAnchor || hoveredMotionAnchor == anchor.selection
        let isAutomatic = anchor.isAutomatic && !isDraggingAnchor
        let help = anchor.isZoom
            ? (isAutomatic ? "自动跟随焦点 · 拖动切换手动定位，双击居中" : "拖动调整缩放焦点，双击居中")
            : (isAutomatic ? "拖动调整构图并保留鼠标跟随，双击居中" : "拖动调整 3D 缩放锚点，双击居中")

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
            .animation(isDraggingAnchor ? nil : SpringMotion.micro, value: active)
            .onHover { hoveredMotionAnchor = $0 ? anchor.selection : nil }
            .editorCursor(isDraggingAnchor ? .closedHand : .pointingHand)
            // Keep input on the 38 pt handle, before position expands the frame.
            .highPriorityGesture(anchorGesture(anchor, scene: scene, start: anchorPoint, canvas: canvasSize))
            .onTapGesture(count: 2) {
                var updated = editorStore.project
                let reference = trackingReference(anchor, at: playbackController.outputTime)
                anchor.set(.init(x: 0.5, y: 0.5), reference: reference, in: &updated)
                do {
                    try editorStore.replaceProject(with: updated,
                        actionName: anchor.isZoom ? "居中缩放焦点" : "居中屏幕 3D 锚点")
                } catch {
                    onError(error.localizedDescription)
                }
            }
            .help(appLocalized(help))
            .accessibilityLabel(appLocalized(anchor.isZoom ? "缩放焦点" : "3D 缩放锚点"))
            .accessibilityHint(appLocalized(anchor.isZoom ? "拖动调整缩放焦点" : "拖动调整 3D 缩放锚点"))
            .position(anchorPoint)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }
}
