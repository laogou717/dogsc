import AppKit
import RecorderCore
import SwiftUI

extension CanvasPreview {
    func cropEditor(canvasSize: CGSize, sourceAspect: CGFloat) -> some View {
        let available = CGSize(
            width: max(canvasSize.width - 36, 2),
            height: max(canvasSize.height - 36, 2)
        )
        let sourceSize = aspectFittedSize(aspectRatio: sourceAspect, inside: available)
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
        return ZStack(alignment: .topLeading) {
            if let image = playbackController.cropStill(for: EditorCropScope.shared.segmentID) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: sourceSize.width, height: sourceSize.height)
                    .position(x: canvasSize.width / 2, y: canvasSize.height / 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            cropDimming(sourceOrigin: sourceOrigin, sourceSize: sourceSize, selection: selectionRect)

            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                // Rule of thirds appears only while the frame is moving.
                .overlay {
                    Path { path in
                        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
                            path.move(to: CGPoint(x: selectionRect.width * fraction, y: 0))
                            path.addLine(to: CGPoint(x: selectionRect.width * fraction, y: selectionRect.height))
                            path.move(to: CGPoint(x: 0, y: selectionRect.height * fraction))
                            path.addLine(to: CGPoint(x: selectionRect.width, y: selectionRect.height * fraction))
                        }
                    }
                    .stroke(.white.opacity(isDragging ? 0.42 : 0), lineWidth: 0.5)
                    .animation(SpringMotion.hover, value: isDragging)
                    .allowsHitTesting(false)
                }
                .overlay {
                    Rectangle()
                        .strokeBorder(EditorTheme.accent, lineWidth: 1.5)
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

            if isDragging {
                EditorCanvasPill {
                    Text(EditorCropGeometry.pixelSizeText(crop, source: sourcePixelSize))
                        .font(.appUI(size: 12, weight: .semibold).monospacedDigit())
                }
                .position(cropSizeChipPosition(for: selectionRect, canvasSize: canvasSize))
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(SpringMotion.micro, value: isDragging)
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    /// Below the frame when there is room, otherwise above it, otherwise
    /// just inside its bottom edge.
    func cropSizeChipPosition(for rect: CGRect, canvasSize: CGSize) -> CGPoint {
        let x = min(max(rect.midX, 60), max(canvasSize.width - 60, 60))
        if rect.maxY + 34 <= canvasSize.height { return CGPoint(x: x, y: rect.maxY + 20) }
        if rect.minY - 34 >= 0 { return CGPoint(x: x, y: rect.minY - 20) }
        return CGPoint(x: x, y: rect.maxY - 24)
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
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if cropDragOrigin == nil { cropDragOrigin = cropDraft.clamped() }
                guard let origin = cropDragOrigin else { return }
                let x = min(
                    max(origin.x + Double(value.translation.width / max(sourceSize.width, 1)), 0),
                    1 - origin.width
                )
                let y = min(
                    max(origin.y + Double(value.translation.height / max(sourceSize.height, 1)), 0),
                    1 - origin.height
                )
                cropDraft = NormalizedCrop(x: x, y: y, width: origin.width, height: origin.height)
            }
}
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush(); cropDragOrigin = nil }
    }

    func cropResizeGesture(handle: CropHandle, sourceSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                EditorDragFrameCoalescer.shared.submit {
                if cropDragOrigin == nil { cropDragOrigin = cropDraft.clamped() }
                guard let origin = cropDragOrigin else { return }
                let dx = Double(value.translation.width / max(sourceSize.width, 1))
                let dy = Double(value.translation.height / max(sourceSize.height, 1))
                cropDraft = resizedCrop(origin, handle: handle, dx: dx, dy: dy)
            }
}
            .onEnded { _ in
                EditorDragFrameCoalescer.shared.flush(); cropDragOrigin = nil }
    }

    func resizedCrop(
        _ origin: NormalizedCrop,
        handle: CropHandle,
        dx: Double,
        dy: Double
    ) -> NormalizedCrop {
        let minimumWidth = max(24 / max(Double(sourcePixelSize.width), 1), 0.02)
        let minimumHeight = max(24 / max(Double(sourcePixelSize.height), 1), 0.02)
        // ⇧ while dragging a corner keeps the current shape; a locked ratio
        // from the inspector always applies.
        let lockedRatio = EditorCropAspectLock.shared.aspect.normalizedRatio(source: sourcePixelSize)
            ?? (NSEvent.modifierFlags.contains(.shift) ? origin.width / max(origin.height, 0.0001) : nil)
        return EditorCropGeometry.resized(
            origin, handle: handle, dx: dx, dy: dy, ratio: lockedRatio,
            minimumWidth: minimumWidth, minimumHeight: minimumHeight
        )
    }

    func aspectFittedSize(aspectRatio: CGFloat, inside bounds: CGSize) -> CGSize {
        let safeAspect = max(aspectRatio, 0.01)
        if bounds.width / max(bounds.height, 1) > safeAspect {
            return CGSize(width: bounds.height * safeAspect, height: bounds.height)
        }
        return CGSize(width: bounds.width, height: bounds.width / safeAspect)
    }
}
