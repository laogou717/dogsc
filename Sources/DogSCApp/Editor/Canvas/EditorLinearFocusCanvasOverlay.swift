import RecorderCore
import SwiftUI

/// Minimalist depth-of-field focal-band guides projected onto the 3D screen.
/// Shows only the two crisp focus-zone boundary lines so the picture stays
/// clean and body tilt drags pass right through unless editing custom position.
struct EditorLinearFocusCanvasOverlay: View {
    @ObservedObject var editorStore: EditorStore
    let clipID: UUID
    let effect: FocusEffect
    let resolvedFocus: FrameFocusScene?
    let screen: FrameScreenScene
    let sourceAspect: CGFloat
    let canvasSize: CGSize
    let onError: (String) -> Void
    @State private var origin: FocusEffect?
    @State private var interactionID: UUID?
    @State private var hoveredHandle: Handle?
    private enum Handle: Equatable { case position, direction, region(Int) }

    private var crop: NormalizedCrop { screen.sourceCrop.clamped() }
    private var plane: CGRect {
        let w = crop.width * max(sourceAspect, 0.01), h = crop.height
        let base = screen.baseRect, final = screen.finalRect
        let scale = min(base.width / max(w, 0.001), base.height / max(h, 0.001))
            * final.width / max(base.width, 0.001)
        return CGRect(x: final.x + (final.width - w * scale) / 2,
                      y: final.y + (final.height - h * scale) / 2,
                      width: w * scale, height: h * scale)
    }
    private var shortEdge: CGFloat { min(plane.width, plane.height) }
    private var mapper: ProjectedScreenPointMapper? { screen.projectedQuad.projector(from: screen.projectionRect) }

    private var activeCenterNormalized: NormalizedPoint {
        resolvedFocus?.center ?? effect.center
    }

    private var activeAngleDegrees: Double {
        resolvedFocus?.resolvedAngleDegrees ?? effect.angleDegrees ?? 0
    }

    private func centerPoint(for normalized: NormalizedPoint) -> CGPoint {
        let clampedX = min(max(normalized.x, crop.x), crop.x + crop.width)
        let clampedY = min(max(normalized.y, crop.y), crop.y + crop.height)
        return CGPoint(x: plane.minX + (clampedX - crop.x) / crop.width * plane.width,
                       y: plane.minY + (clampedY - crop.y) / crop.height * plane.height)
    }
    private func projected(_ point: CGPoint) -> CGPoint {
        let result = mapper?.project(CompositionPoint(x: point.x, y: point.y))
        return CGPoint(x: result?.x ?? point.x, y: result?.y ?? point.y)
    }
    private func tangent(degrees: Double) -> CGPoint {
        let angle = degrees * .pi / 180
        return CGPoint(x: cos(angle), y: sin(angle))
    }
    private func offset(_ point: CGPoint, along direction: CGPoint, by distance: CGFloat) -> CGPoint {
        CGPoint(x: point.x + direction.x * distance, y: point.y + direction.y * distance)
    }
    private func projectedAngle(at point: CGPoint, along direction: CGPoint) -> Double {
        let a = projected(point), b = projected(offset(point, along: direction, by: 2))
        return atan2(b.y - a.y, b.x - a.x) * 180 / .pi
    }

    var body: some View {
        let c = centerPoint(for: activeCenterNormalized)
        let t = tangent(degrees: activeAngleDegrees)
        let n = CGPoint(x: -t.y, y: t.x)
        let radius = effect.clearHalfWidth(shortEdge: shortEdge)
        let allowsCustomPositionDrag = effect.target == .fixed
        let showsRotationHandle = !effect.alignsWithScreenTilt

        ZStack(alignment: .topLeading) {
            if allowsCustomPositionDrag {
                let band = clearBandPath(center: c, normal: n, radius: radius)
                band.fill(.clear)
                    .contentShape(band)
                    .gesture(drag(.position))
                    .onHover { hoveredHandle = $0 ? .position : nil }
                    .help(appLocalized("拖动清晰带移动对焦位置"))
                    .accessibilityHidden(true)
            }

            ForEach([-1, 1], id: \.self) { side in
                let inner = offset(c, along: n, by: radius * CGFloat(side))
                guide(at: inner, tangent: t, role: .region(side))
            }

            if showsRotationHandle {
                let rotationPoint = offset(c, along: t, by: shortEdge * 0.34)
                rotationHandle(at: rotationPoint, rotation: projectedAngle(at: rotationPoint, along: t))
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .coordinateSpace(name: "mainLinearFocus")
        // Rotation is pointer-driven; implicit animation would unwind 359°→0°.
        .transaction { $0.animation = nil }
        .onDisappear { finish() }
        .onChange(of: editorStore.interaction?.id) { _, id in
            if let owned = interactionID, owned != id { origin = nil; interactionID = nil }
        }
    }

    private func clearBandPath(center: CGPoint, normal: CGPoint, radius: CGFloat) -> Path {
        guard mapper != nil, plane.width > 0, plane.height > 0 else { return Path() }
        var vertices = [
            CGPoint(x: plane.minX, y: plane.minY), CGPoint(x: plane.maxX, y: plane.minY),
            CGPoint(x: plane.maxX, y: plane.maxY), CGPoint(x: plane.minX, y: plane.maxY)
        ]
        for side in [CGFloat(-1), CGFloat(1)] {
            func distance(_ p: CGPoint) -> CGFloat {
                ((p.x - center.x) * normal.x + (p.y - center.y) * normal.y) * side - radius
            }
            guard var previous = vertices.last else { return Path() }
            var clipped: [CGPoint] = []
            var previousDistance = distance(previous)
            for current in vertices {
                let currentDistance = distance(current)
                if (previousDistance <= 0) != (currentDistance <= 0) {
                    let fraction = previousDistance / (previousDistance - currentDistance)
                    clipped.append(CGPoint(x: previous.x + (current.x - previous.x) * fraction,
                                           y: previous.y + (current.y - previous.y) * fraction))
                }
                if currentDistance <= 0 { clipped.append(current) }
                previous = current
                previousDistance = currentDistance
            }
            vertices = clipped
        }
        guard vertices.count >= 3, let first = vertices.first else { return Path() }
        return Path { path in
            path.move(to: projected(first))
            for vertex in vertices.dropFirst() { path.addLine(to: projected(vertex)) }
            path.closeSubpath()
        }
    }

    private func guide(at point: CGPoint, tangent: CGPoint, role: Handle) -> some View {
        let path = linePath(at: point, tangent: tangent)
        let emphasized = hoveredHandle == role || origin != nil
        let stroke = StrokeStyle(lineWidth: emphasized ? 1.5 : 0.9)
        return path.stroke(.black.opacity(emphasized ? 0.42 : 0.2), style: StrokeStyle(lineWidth: stroke.lineWidth + 1))
            .overlay(path.stroke(.white.opacity(emphasized ? 0.95 : 0.38), style: stroke))
            .contentShape(path.strokedPath(StrokeStyle(lineWidth: 10)))
            .highPriorityGesture(drag(role))
            .onHover { hoveredHandle = $0 ? role : nil }
            .help(appLocalized("拖动边界线调整清晰范围"))
    }

    private func linePath(at point: CGPoint, tangent: CGPoint) -> Path {
        var lower = -CGFloat.greatestFiniteMagnitude, upper = CGFloat.greatestFiniteMagnitude
        for (position, direction, minimum, maximum) in [
            (point.x, tangent.x, plane.minX, plane.maxX),
            (point.y, tangent.y, plane.minY, plane.maxY)
        ] {
            if abs(direction) < 0.00001 {
                if position < minimum || position > maximum { return Path() }
            } else {
                let a = (minimum - position) / direction, b = (maximum - position) / direction
                lower = max(lower, min(a, b)); upper = min(upper, max(a, b))
            }
        }
        guard lower <= upper else { return Path() }
        return Path { path in
            path.move(to: projected(offset(point, along: tangent, by: lower)))
            path.addLine(to: projected(offset(point, along: tangent, by: upper)))
        }
    }

    private func handlePoint(_ point: CGPoint) -> CGPoint {
        let p = projected(point)
        return CGPoint(x: min(max(p.x, 18), max(canvasSize.width - 18, 18)),
                       y: min(max(p.y, 18), max(canvasSize.height - 18, 18)))
    }

    private func rotationHandle(at point: CGPoint, rotation: Double) -> some View {
        // Attach hover & gesture BEFORE `.position(...)` so hit-testing stays
        // strictly inside the 28×28 circle and never steals canvas body drags.
        EditorLinearFocusRotationHandle(
            rotation: rotation,
            isActive: hoveredHandle == .direction || origin != nil
        )
        .frame(width: 28, height: 28)
        .contentShape(Circle())
        .onHover { hoveredHandle = $0 ? .direction : nil }
        .highPriorityGesture(drag(.direction))
        .help(appLocalized("旋转清晰带方向"))
        .accessibilityLabel(appLocalized("旋转清晰带方向"))
        .position(handlePoint(point))
    }

    private func drag(_ role: Handle) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("mainLinearFocus"))
            .onChanged { value in
                guard editorStore.selection == .screenMotion(clipID) else { return }
                if origin == nil {
                    var startEffect = effect
                    startEffect.angleDegrees = activeAngleDegrees
                    if role == .position {
                        startEffect.center = activeCenterNormalized
                    }
                    origin = startEffect
                    _ = editorStore.beginContinuousInteraction(commandScope: .selection,
                        selection: .screenMotion(clipID))
                    interactionID = editorStore.interaction?.id
                }
                guard var updated = origin, editorStore.interaction?.id == interactionID,
                      let start = mapper?.unproject(CompositionPoint(x: value.startLocation.x, y: value.startLocation.y)),
                      let current = mapper?.unproject(CompositionPoint(x: value.location.x, y: value.location.y)) else { return }
                let c = centerPoint(for: role == .position ? updated.center : activeCenterNormalized)
                let t = tangent(degrees: updated.angleDegrees ?? activeAngleDegrees)
                let dx = current.x - start.x, dy = current.y - start.y
                let normalDelta = dx * -t.y + dy * t.x
                updated.shape = .linear
                switch role {
                case .position:
                    updated.target = .fixed
                    updated.center = NormalizedPoint(
                        x: min(max(updated.center.x + dx / max(plane.width, 1) * crop.width, crop.x), crop.x + crop.width),
                        y: min(max(updated.center.y + dy / max(plane.height, 1) * crop.height, crop.y), crop.y + crop.height))
                case .direction:
                    updated.autoAlignTilt = false
                    let initial = atan2(start.y - c.y, start.x - c.x)
                    let currentAngle = atan2(current.y - c.y, current.x - c.x)
                    let delta = atan2(sin(currentAngle - initial), cos(currentAngle - initial))
                    updated.angleDegrees = FocusEffect.normalizedAngle((updated.angleDegrees ?? 0) + delta * 180 / .pi)
                case let .region(side):
                    updated.size = min(max(updated.size + normalDelta * Double(side) * 2 / max(shortEdge, 1), 0.1), 1)
                }
                let nextEffect = updated
                EditorDragFrameCoalescer.shared.submit {
                    guard editorStore.interaction?.id == interactionID else { return }
                    editorStore.updateInteraction { project in
                        guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == clipID }) else { return }
                        project.timeline.screenMotionClips[index].focusEffect = nextEffect
                    }
                }
            }.onEnded { _ in
                EditorDragFrameCoalescer.shared.flush()
                finish()
            }
    }
    private func finish() {
        defer { origin = nil; interactionID = nil }
        guard let owned = interactionID, editorStore.interaction?.id == owned else { return }
        do { _ = try editorStore.commitInteraction(actionName: "调整景深模糊") }
        catch { editorStore.cancelInteraction(); onError(error.localizedDescription) }
    }
}
