import AppKit
import RecorderCore
import SwiftUI

extension CanvasPreview {
    func cropSourceSize(for canvas: CGSize) -> CGSize {
        let bounds = CGSize(width: max(canvas.width - 22, 2), height: max(canvas.height - 22, 2))
        return aspectFittedSize(aspectRatio: sourceAspectRatio, inside: bounds)
    }

    func cropEditor(canvasSize: CGSize) -> some View {
        let sourceSize = cropSourceSize(for: canvasSize)
        let sourceOrigin = CGPoint(
            x: (canvasSize.width - sourceSize.width) / 2,
            y: (canvasSize.height - sourceSize.height) / 2
        )
        let crop = cropDraft.clamped()
        let selectionRect = CGRect(
            x: sourceOrigin.x + CGFloat(crop.x) * sourceSize.width,
            y: sourceOrigin.y + CGFloat(crop.y) * sourceSize.height,
            width: CGFloat(crop.width) * sourceSize.width,
            height: CGFloat(crop.height) * sourceSize.height
        )
        let isDragging = cropDragOrigin != nil
        let showGrid = editorStore.cropSession.showsGrid
        return ZStack(alignment: .topLeading) {
            cropDimming(sourceOrigin: sourceOrigin, sourceSize: sourceSize, selection: selectionRect)

            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .overlay {
                    Path { path in
                        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
                            path.move(to: CGPoint(x: selectionRect.width * fraction, y: 0))
                            path.addLine(to: CGPoint(x: selectionRect.width * fraction, y: selectionRect.height))
                            path.move(to: CGPoint(x: 0, y: selectionRect.height * fraction))
                            path.addLine(to: CGPoint(x: selectionRect.width, y: selectionRect.height * fraction))
                        }
                    }
                    .stroke(.white.opacity(showGrid ? (isDragging ? 0.62 : 0.42) : 0), lineWidth: 0.65)
                    .animation(SpringMotion.hover, value: isDragging)
                    .allowsHitTesting(false)
                }
                .overlay {
                    Rectangle()
                        .strokeBorder(.white.opacity(0.92), lineWidth: 1)
                        .shadow(color: .black.opacity(0.25), radius: 1)
                        .allowsHitTesting(false)
                }
                .frame(width: selectionRect.width, height: selectionRect.height)
                .position(x: selectionRect.midX, y: selectionRect.midY)
                .gesture(cropMoveGesture(sourceSize: sourceSize))
                .editorCursor(.openHand)
                // Canvas dragging remains the direct-manipulation path. The
                // margin fields in the inspector are the precise
                // keyboard/VoiceOver path, so this mouse-only layer must not
                // become an inert accessibility stop.
                .accessibilityHidden(true)

            ForEach(CropHandle.allCases, id: \.self) { handle in
                cropHandle(handle, in: selectionRect, sourceSize: sourceSize)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    func cropSourceProject() -> RecorderProject {
        EditorCropPresentation.rawFrameProject(project)
    }

    func cropSourceScene(
        project cropProject: RecorderProject,
        size: CGSize,
        sourceAspect: CGFloat
    ) -> FrameScene {
        // The frame being cropped is the one under the playhead, so the
        // scene is evaluated there too (never the opening at 0 s).
        var scene = FrameSceneEvaluator.scene(
            project: cropProject,
            time: playbackController.latestOutputTime,
            canvasSize: CompositionSize(
                width: Double(size.width),
                height: Double(size.height)
            ),
            sourceAspectRatio: Double(sourceAspect),
            pointerEvaluation: PointerTrackEvaluation(position: nil, cursor: nil),
            cursorMetrics: nil,
            zoomTrack: ZoomAnimationTrack([])
        )
        scene.insertedMotion = nil
        return scene
    }

    func cropSourceFrame(
        project cropProject: RecorderProject,
        size: CGSize,
        sourceAspect: CGFloat
    ) -> SharedPreviewPlaybackFrame {
        let scene = cropSourceScene(
            project: cropProject,
            size: size,
            sourceAspect: sourceAspect
        )
        return SharedPreviewPlaybackFrame(
            renderPlan: FrameRenderPlan(
                outputDuration: 0,
                frameRate: cropProject.exportSettings.frameRate.rawValue,
                scene: scene
            ),
            semanticScene: scene
        )
    }

    func cropDimming(
        sourceOrigin: CGPoint,
        sourceSize: CGSize,
        selection: CGRect
    ) -> some View {
        Path { path in
            path.addRect(CGRect(origin: sourceOrigin, size: sourceSize))
            path.addRect(selection)
        }
        .fill(Color.black.opacity(0.52), style: FillStyle(eoFill: true))
        .allowsHitTesting(false)
    }

    func cropHandle(
        _ handle: CropHandle,
        in rect: CGRect,
        sourceSize: CGSize
    ) -> some View {
        let position = cropHandlePosition(handle, in: rect)
        return CropHandleGlyph(handle: handle)
            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
            .frame(width: 30, height: 30)
            .contentShape(Rectangle())
            .editorCursor(cropCursor(for: handle))
            .position(position)
            .highPriorityGesture(cropResizeGesture(handle: handle, sourceSize: sourceSize))
            .accessibilityHidden(true)
    }

    func cropCursor(for handle: CropHandle) -> NSCursor {
        switch handle {
        case .top, .bottom: .resizeUpDown
        case .left, .right: .resizeLeftRight
        case .topLeft, .topRight, .bottomRight, .bottomLeft: .crosshair
        }
    }

    func cropHandlePosition(_ handle: CropHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    func cropMoveGesture(sourceSize: CGSize) -> some Gesture {
        dragCrop { origin, translation in
            let w = max(sourcePixelSize.width, 1), h = max(sourcePixelSize.height, 1)
            let dx = (translation.width * w / max(sourceSize.width, 1)).rounded() / w
            let dy = (translation.height * h / max(sourceSize.height, 1)).rounded() / h
            return NormalizedCrop(
                x: min(max(origin.x + dx, 0), 1 - origin.width),
                y: min(max(origin.y + dy, 0), 1 - origin.height),
                width: origin.width, height: origin.height)
        }
    }

    func cropResizeGesture(handle: CropHandle, sourceSize: CGSize) -> some Gesture {
        dragCrop { origin, translation in
            resizedCrop(origin, handle: handle,
                        dx: translation.width / max(sourceSize.width, 1),
                        dy: translation.height / max(sourceSize.height, 1))
        }
    }

    private func dragCrop(_ resolve: @escaping (NormalizedCrop, CGSize) -> NormalizedCrop) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if cropDragOrigin == nil { cropDragOrigin = cropDraft.clamped() }
                guard let origin = cropDragOrigin else { return }
                EditorDragFrameCoalescer.shared.submit {
                    cropDraft = resolve(origin, value.translation)
                }
            }
            .onEnded { value in
                EditorDragFrameCoalescer.shared.flush()
                if let origin = cropDragOrigin { cropDraft = resolve(origin, value.translation) }
                cropDragOrigin = nil
            }
    }

    func resizedCrop(
        _ origin: NormalizedCrop,
        handle: CropHandle,
        dx: Double,
        dy: Double
    ) -> NormalizedCrop {
        let minimumWidth = EditorCropGeometry.minimumFraction(for: sourcePixelSize.width)
        let minimumHeight = EditorCropGeometry.minimumFraction(for: sourcePixelSize.height)
        // ⇧ while dragging a corner keeps the current shape; a locked ratio
        // from the inspector always applies.
        let lockedRatio = editorStore.cropSession.aspect.normalizedRatio(source: sourcePixelSize)
            ?? (NSEvent.modifierFlags.contains(.shift) ? origin.width / max(origin.height, 0.0001) : nil)
        let result = EditorCropGeometry.resized(
            origin, handle: handle, dx: dx, dy: dy, ratio: lockedRatio,
            minimumWidth: minimumWidth, minimumHeight: minimumHeight
        )
        return lockedRatio == nil ? EditorCropGeometry.aligned(result, source: sourcePixelSize) : result
    }

    func aspectFittedSize(aspectRatio: CGFloat, inside bounds: CGSize) -> CGSize {
        let safeAspect = max(aspectRatio, 0.01)
        if bounds.width / max(bounds.height, 1) > safeAspect {
            return CGSize(width: bounds.height * safeAspect, height: bounds.height)
        }
        return CGSize(width: bounds.width, height: bounds.width / safeAspect)
    }
}

/// Transform the existing raw monitor (including the decoder's exact still),
/// so previewing a crop never creates a new player or changes the inspector.
struct EditorCropViewport {
    let scale: CGFloat
    let translation: CGSize
    let size: CGSize

    init(box: NormalizedCrop?, source: CGSize) {
        guard let box else {
            scale = 1
            translation = .zero
            size = source
            return
        }
        let crop = box.clamped()
        let fit = 1 / max(crop.width, crop.height)
        scale = fit
        size = CGSize(width: source.width * crop.width * fit, height: source.height * crop.height * fit)
        translation = CGSize(
            width: (0.5 - crop.x - crop.width / 2) * source.width * fit,
            height: (0.5 - crop.y - crop.height / 2) * source.height * fit)
    }
}
