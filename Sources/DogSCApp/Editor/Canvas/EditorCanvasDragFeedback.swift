import Foundation
import RecorderCore
import SwiftUI

/// Observed only by the floating readout. Changing the inspector value
/// should not publish an extra project or timeline update on every drag.
@MainActor @Observable
final class CanvasParameterFeedback {
    struct Value: Equatable {
        let owner: UUID
        let title: String
        let text: String
    }
    private(set) var value: Value?
    func display(owner: UUID, title: String, text: String?) {
        if let text { value = Value(owner: owner, title: title, text: text) }
        else if value?.owner == owner { value = nil }
    }
}

private struct CanvasParameterPill: View {
    let feedback: CanvasParameterFeedback
    var body: some View {
        ZStack {
            if let value = feedback.value {
                EditorCanvasPill {
                    Text(appLocalized(value.title)).foregroundStyle(.white.opacity(0.7))
                    Text(value.text)
                        .font(.appUI(size: 12, weight: .semibold).monospacedDigit())
                }
                .transition(.opacity)
            }
        }
        .animation(SpringMotion.snappy, value: feedback.value?.owner)
    }
}

struct CanvasManipulationReadout {
    let systemImage: String
    let title: String
    let value: String
    let objectY: Double
}

extension CanvasPreview {
    var directCanvasManipulationSelection: EditorSelection? {
        if let canvasPinchSelection { return canvasPinchSelection }
        if let zoomFocusDragOrigin { return .zoom(zoomFocusDragOrigin.id) }
        if let screenTiltOrigin { return .screenMotion(screenTiltOrigin.id) }
        if let screenRotationOrigin { return .screenMotion(screenRotationOrigin.id) }
        if screenScaleOrigin != nil { return screenScaleScope?.selection }
        if screenDragOrigin != nil { return screenDragScope?.selection }
        if cameraSizeOrigin != nil { return cameraSizeScope?.selection }
        if cameraDragOrigin != nil { return cameraDragScope?.selection }
        if let stickerRotationOrigin { return .sticker(stickerRotationOrigin.id) }
        if let overlayResizeSelection { return overlayResizeSelection }
        if let overlayDragSelection { return overlayDragSelection }
        if mosaicDragOrigin != nil || mosaicResizeOrigin != nil {
            return editorStore.interaction?.selection
        }
        return nil
    }

    var isDirectCanvasManipulation: Bool {
        directCanvasManipulationSelection != nil
    }

    @ViewBuilder
    func canvasManipulationFeedback(canvasSize: CGSize) -> some View {
        ZStack {
            if let (x, y) = gapGuides {
                CanvasGapMarks(x: x, y: y)
            }
            if let canvasSnapGuideX {
                canvasSnapGuide(
                    from: CGPoint(x: canvasSnapGuideX * canvasSize.width, y: 0),
                    to: CGPoint(
                        x: canvasSnapGuideX * canvasSize.width,
                        y: canvasSize.height
                    ),
                    canvasSize: canvasSize
                )
            }
            if let canvasSnapGuideY {
                canvasSnapGuide(
                    from: CGPoint(x: 0, y: canvasSnapGuideY * canvasSize.height),
                    to: CGPoint(
                        x: canvasSize.width,
                        y: canvasSnapGuideY * canvasSize.height
                    ),
                    canvasSize: canvasSize
                )
            }
            if let canvasSnapGuideX, let canvasSnapGuideY {
                Circle()
                    .fill(EditorTheme.backgroundDeep)
                    .overlay {
                        Circle().stroke(EditorTheme.mediaAccent, lineWidth: 1.25)
                    }
                    .frame(width: 7, height: 7)
                    .position(
                        x: canvasSnapGuideX * canvasSize.width,
                        y: canvasSnapGuideY * canvasSize.height
                    )
            }

            if let readout = canvasManipulationReadout() {
                EditorCanvasPill {
                    Text(appLocalized(readout.title))
                        .foregroundStyle(Color.white.opacity(0.7))
                    Text(readout.value)
                        .font(.appUI(size: 12, weight: .semibold).monospacedDigit())
                }
                .position(
                    x: canvasSize.width / 2,
                    y: readout.objectY < 0.25 && canvasSize.height > 120
                        ? max(canvasSize.height - 26, 26)
                        : 26
                )
                .transaction { $0.animation = nil }
            } else if !isDirectCanvasManipulation {
                CanvasParameterPill(feedback: editorStore.canvasParameter)
                    .position(x: canvasSize.width / 2, y: 26)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    func canvasManipulationReadout() -> CanvasManipulationReadout? {
        guard let selection = directCanvasManipulationSelection else { return nil }
        let preview = editorStore.previewProject
        switch selection {
        case .screen, .screenMotion:
            let scope = EditorCanvasEditScope(selection: selection)
            guard let position = scope.position(in: preview),
                  let scale = scope.scale(in: preview) else { return nil }
            if let origin = screenRotationOrigin,
               let clip = preview.timeline.screenMotionClips.first(where: { $0.id == origin.id }) {
                return CanvasManipulationReadout(
                    systemImage: "rotate.right", title: "平面旋转",
                    value: EditorSliderValueFormat.compact(clip.target.rotationZ, unit: "°", digits: 1),
                    objectY: position.y
                )
            }
            if let screenTiltOrigin,
               let clip = preview.timeline.screenMotionClips.first(where: { $0.id == screenTiltOrigin.id }) {
                return CanvasManipulationReadout(
                    systemImage: "move.3d",
                    title: "3D 倾斜",
                    value: String(
                        format: "X %@ · Y %@",
                        EditorSliderValueFormat.compact(clip.target.rotationX, unit: "°", digits: 1),
                        EditorSliderValueFormat.compact(clip.target.rotationY, unit: "°", digits: 1)
                    ),
                    objectY: position.y
                )
            }
            if screenScaleOrigin != nil || canvasPinchSelection == selection {
                return CanvasManipulationReadout(
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    title: "屏幕大小",
                    value: EditorSliderValueFormat.compact(scale, unit: "×"),
                    objectY: position.y
                )
            }
            return normalizedPositionReadout(
                systemImage: "rectangle.on.rectangle",
                title: selection == .screen ? "屏幕位置" : "缩放锚点",
                position: position
            )

        case let .zoom(id):
            guard let clip = preview.zoomAnimations.first(where: { $0.id == id }) else { return nil }
            if zoomFocusDragOrigin?.id == id {
                return normalizedPositionReadout(
                    systemImage: "scope",
                    title: "缩放焦点",
                    position: clip.focus
                )
            }
            guard canvasPinchSelection == selection else { return nil }
            return CanvasManipulationReadout(
                systemImage: "scope",
                title: "放大比例",
                value: EditorSliderValueFormat.compact(clip.scale, unit: "×"),
                objectY: clip.focus.y
            )

        case .camera, .cameraMotion:
            let scope = EditorCanvasEditScope(selection: selection)
            guard let position = scope.position(in: preview),
                  let scale = scope.scale(in: preview) else { return nil }
            if cameraSizeOrigin != nil {
                return CanvasManipulationReadout(
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    title: "摄像头大小",
                    value: "\(Int((scale * 100).rounded()))%",
                    objectY: position.y
                )
            }
            return normalizedPositionReadout(
                systemImage: "video.fill",
                title: "摄像头位置",
                position: position
            )

        case let .mosaic(id):
            guard let clip = preview.timeline.mosaicClips.first(
                where: { $0.id == id }
            ) else { return nil }
            let rect = clip.sourceRect.clamped()
            if overlayResizeSelection == selection || mosaicResizeOrigin != nil {
                return CanvasManipulationReadout(
                    systemImage: "viewfinder",
                    title: "区域大小",
                    value: "W \(percent(rect.width)) · H \(percent(rect.height))",
                    objectY: rect.y + rect.height / 2
                )
            }
            return CanvasManipulationReadout(
                systemImage: "viewfinder",
                title: "区域位置",
                value: "X \(percent(rect.x + rect.width / 2)) · Y \(percent(rect.y + rect.height / 2))",
                objectY: rect.y + rect.height / 2
            )

        case let .sticker(id):
            guard let clip = preview.timeline.stickerClips.first(
                where: { $0.id == id }
            ) else { return nil }
            if stickerRotationOrigin?.id == id {
                let snapped = [-180.0, -90, 0, 90, 180].contains {
                    abs(clip.rotationDegrees - $0) < 0.001
                }
                return CanvasManipulationReadout(
                    systemImage: "rotate.right",
                    title: "贴图旋转",
                    value: String(
                        format: snapped ? appLocalized("%.0f° · 已吸附") : "%.1f°",
                        clip.rotationDegrees
                    ),
                    objectY: clip.position.y
                )
            }
            if overlayResizeSelection == selection {
                return CanvasManipulationReadout(
                    systemImage: "photo",
                    title: "贴图大小",
                    value: "W \(percent(clip.width))",
                    objectY: clip.position.y
                )
            }
            return normalizedPositionReadout(
                systemImage: "photo",
                title: "贴图位置",
                position: clip.position
            )

        default:
            return nil
        }
    }

    func normalizedPositionReadout(
        systemImage: String,
        title: String,
        position: NormalizedPoint
    ) -> CanvasManipulationReadout {
        CanvasManipulationReadout(
            systemImage: systemImage,
            title: title,
            value: "X \(percent(position.x)) · Y \(percent(position.y))",
            objectY: position.y
        )
    }

    func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    func canvasSnapGuide(
        from start: CGPoint,
        to end: CGPoint,
        canvasSize: CGSize
    ) -> some View {
        Path { path in
            path.move(to: start)
            path.addLine(to: end)
        }
        .stroke(.black.opacity(0.46), style: StrokeStyle(lineWidth: 2.5, dash: [3, 3]))
        .overlay {
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
            .stroke(EditorTheme.mediaAccent, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    func clearCanvasManipulationPresentation() {
        screenDragOrigin = nil
        screenDragScope = nil
        screenScaleOrigin = nil
        screenScaleScope = nil
        canvasPinchSelection = nil
        canvasPinchOriginScale = nil
        zoomFocusDragOrigin = nil
        screenTiltOrigin = nil
        screenRotationOrigin = nil
        screenResizeAxis = nil
        cameraDragOrigin = nil
        cameraDragScope = nil
        cameraSizeOrigin = nil
        cameraSizeScope = nil
        gapGuides = nil
        overlayAlignment = CanvasOverlayAlignment()
        overlayDragOrigin = nil
        overlayDragSelection = nil
        mosaicDragOrigin = nil
        mosaicResizeOrigin = nil
        mosaicResizeCorner = nil
        stickerResizeOrigin = nil
        stickerRotationOrigin = nil
        overlayResizeSelection = nil
        canvasSnapGuideX = nil
        canvasSnapGuideY = nil
        screenCompositorSuppressed = false
        cameraCompositorSuppressed = false
        scheduleScreenDragPreviewClear()
        scheduleCameraDragPreviewClear()
    }
}
