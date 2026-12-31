import RecorderCore
import SwiftUI

/// Keep the reference angle fixed from mouse-down, even when the projected
/// surface or its handles move during a drag.
struct CanvasRotationOrigin {
    let id: UUID
    let rotationDegrees: Double
    let center: CGPoint
    let handle: CGPoint

    func degrees(for translation: CGSize) -> Double {
        let dx = handle.x - center.x
        let dy = handle.y - center.y
        let delta = atan2(dy + translation.height, dx + translation.width) - atan2(dy, dx)
        var angle = (rotationDegrees + delta * 180 / .pi).truncatingRemainder(dividingBy: 360)
        if angle > 180 { angle -= 360 }
        if angle < -180 { angle += 360 }
        let nearest = (angle / 90).rounded() * 90
        return abs(angle - nearest) <= 3 ? nearest : angle
    }
}

struct ScreenResizeGrip {
    let point: CGPoint
    let axis: CGSize

    init(quad: ProjectedScreenQuad, corner: OverlayResizeCorner) {
        let end: CompositionPoint
        let start: CompositionPoint
        switch corner {
        case .topLeft: (end, start) = (quad.topLeft, quad.bottomRight)
        case .topRight: (end, start) = (quad.topRight, quad.bottomLeft)
        case .bottomLeft: (end, start) = (quad.bottomLeft, quad.topRight)
        case .bottomRight: (end, start) = (quad.bottomRight, quad.topLeft)
        }
        point = CGPoint(x: end.x, y: end.y)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let gain = (abs(dx) + abs(dy)) / max(0.000001, dx * dx + dy * dy)
        axis = CGSize(width: dx * gain, height: dy * gain)
    }

    func position(inside size: CGSize?) -> CGPoint {
        guard let size else { return point }
        return CGPoint(x: min(max(point.x, 7), max(7, size.width - 7)),
                       y: min(max(point.y, 7), max(7, size.height - 7)))
    }

    /// Convert total mouse travel to a uniform scale change. The material's
    /// alignment point stays fixed and the projection is frozen at mouse-down.
    func scaleAxis(in rect: CompositionRect, alignment: NormalizedPoint, scale: Double) -> CGSize {
        var dx = point.x - (rect.x + rect.width * alignment.x)
        var dy = point.y - (rect.y + rect.height * alignment.y)
        // A corner pinned to the alignment point has no lever arm.
        if hypot(dx, dy) < 0.15 * hypot(rect.width, rect.height) {
            dx = point.x - rect.midX
            dy = point.y - rect.midY
        }
        let factor = scale / max(1, dx * dx + dy * dy)
        return CGSize(width: dx * factor, height: dy * factor)
    }
}

extension CanvasPreview {
    func screenRotationHandle(clip: ScreenMotionClip, scene: FrameScreenScene, canvasSize: CGSize) -> some View {
        let pivot = CGPoint(x: scene.finalRect.x + scene.finalRect.width * scene.projectionAnchor.x,
                            y: scene.finalRect.y + scene.finalRect.height * scene.projectionAnchor.y)
        let handle = Self.rotationHandlePosition(scene.projectedQuad, pivot: pivot, size: canvasSize)
        let active = screenRotationOrigin?.id == clip.id
        return Circle()
            .fill(active ? EditorTheme.selectionTint : .white)
            .overlay(Circle().strokeBorder(active ? .white : EditorTheme.selectionTint, lineWidth: 1.3))
            .overlay(AppLineIcon(kind: .rotate, size: 13).foregroundStyle(active ? .white : EditorTheme.selectionTint))
            .frame(width: 23, height: 23)
            .shadow(color: .black.opacity(0.21), radius: 3, y: 1)
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .editorCursor(active ? .closedHand : .openHand)
            .help(appLocalized("拖动旋转，双击恢复水平"))
            .accessibilityLabel(appLocalized("平面旋转"))
            .accessibilityValue(EditorSliderValueFormat.compact(clip.target.rotationZ, unit: "°", digits: 1))
            .accessibilityIdentifier("editor.canvas.screenRotation")
            .highPriorityGesture(rotationGesture(clip, pivot: pivot, handle: handle))
            .onTapGesture(count: 2) {
                var timeline = editorStore.project.timeline
                guard let index = timeline.screenMotionClips.firstIndex(where: { $0.id == clip.id }) else { return }
                timeline.screenMotionClips[index].target.rotationZ = 0
                replaceOverlayTimeline(timeline, actionName: "重置平面旋转")
            }
            .position(handle)
    }

    static func rotationHandlePosition(_ quad: ProjectedScreenQuad, pivot: CGPoint, size: CGSize) -> CGPoint {
        let dx = quad.topRight.x - quad.topLeft.x
        let dy = quad.topRight.y - quad.topLeft.y
        let length = max(1, hypot(dx, dy))
        let x = (quad.topRight.x + quad.topLeft.x) / 2 + 23 * dy / length
        let y = (quad.topRight.y + quad.topLeft.y) / 2 - 23 * dx / length
        var handle = CGPoint(x: min(max(x, 18), max(size.width - 18, 18)),
                             y: min(max(y, 18), max(size.height - 18, 18)))
        // Large shots can push the entire top edge offscreen. Leave room for
        // both the focus puck and the quick controls along the upper left.
        if handle.y < 54 && handle.x < 282 { handle.y = min(size.height / 2, 68) }
        if hypot(handle.x - pivot.x, handle.y - pivot.y) < 45 {
            handle.x = handle.x < size.width / 2 ? min(handle.x + 80, size.width - 18) : max(handle.x - 80, 18)
        }
        return handle
    }

    private func rotationGesture(_ clip: ScreenMotionClip, pivot: CGPoint, handle: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                    if screenRotationOrigin == nil {
                        onCanvasFocused()
                        editorStore.cancelInteraction()
                        editorStore.beginInteraction(tool: .editScreenMotion, selection: .screenMotion(clip.id))
                        screenRotationOrigin = CanvasRotationOrigin(
                            id: clip.id, rotationDegrees: clip.target.rotationZ, center: pivot, handle: handle)
                    }
                    guard let origin = screenRotationOrigin, origin.id == clip.id else { return }
                    let degrees = origin.degrees(for: value.translation)
                    editorStore.updateInteraction { project in
                        guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == clip.id }) else { return }
                        project.timeline.screenMotionClips[index].target.rotationZ = degrees
                    }
                }
            }
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                guard screenRotationOrigin?.id == clip.id else { return }
                commitCanvasInteraction(actionName: "调整屏幕平面旋转")
                screenRotationOrigin = nil
            }
    }
}
