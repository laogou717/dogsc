import AppKit
import RecorderCore
import SwiftUI

/// Live mask-framing crop pad for camera bubbles and masked overlay videos.
/// Renders the actual frame behind a translucent aperture matching the active
/// mask shape: drag to pan 1:1 with the subject (respecting horizontal mirror),
/// two-finger pinch to zoom inside the mask, double-click to reset.
struct EditorMaskFramingPad: View {
    @ObservedObject var editorStore: EditorStore
    let previewImage: NSImage?
    let sourceAspectRatio: Double
    let maskAspectRatio: Double
    let maskCornerFraction: Double
    let isMirrored: Bool
    @Binding var position: NormalizedPoint
    @Binding var scale: Double
    var scaleRange: ClosedRange<Double> = 1...3
    let commandScope: EditorInteractionCommandScope
    var selection: EditorSelection? = nil
    let positionActionName: String
    let scaleActionName: String
    let onReset: () -> Void
    let onError: (String) -> Void

    @State private var dragOrigin: NormalizedPoint?
    @State private var pinchOriginScale: Double?
    @State private var isCoordinateEditing = false
    @State private var isHovered = false
    @State private var snappedX = false
    @State private var snappedY = false

    private let padHeight: CGFloat = 168

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            framingSurface

            HStack(spacing: 8) {
                EditorPairedParameterReadouts(
                    first: EditorPairedParameterValue(
                        title: "X",
                        accessibilityTitle: "蒙版取景 X",
                        value: clamp01(position.x),
                        range: 0...1,
                        displayText: EditorSliderValueFormat.percent.text(for: clamp01(position.x)),
                        inputFormat: .percent
                    ),
                    second: EditorPairedParameterValue(
                        title: "Y",
                        accessibilityTitle: "蒙版取景 Y",
                        value: clamp01(position.y),
                        range: 0...1,
                        displayText: EditorSliderValueFormat.percent.text(for: clamp01(position.y)),
                        inputFormat: .percent
                    ),
                    onChanged: { x, y in
                        beginInteractionIfNeeded()
                        position = NormalizedPoint(x: x, y: y)
                    },
                    onEnded: { endInteraction(actionName: positionActionName) },
                    onCancelled: { cancelInteraction() },
                    onEditingChanged: { isCoordinateEditing = $0 },
                    onTextPreviewValidityChanged: { isValid in
                        updateEditorTextPreviewValidity(
                            store: editorStore,
                            isValid: isValid,
                            commandScope: commandScope,
                            selection: selection,
                            actionName: positionActionName
                        )
                    }
                )
                Button(action: onReset) {
                    EditorSymbol("scope", size: 18)
                        .font(.appUI(size: 13))
                        .frame(width: 32, height: 30)
                }
                .buttonStyle(EditorSoftRaisedButtonStyle())
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.compact, style: .continuous))
                .disabled(isDefaultFraming)
                .help(appLocalized("重置蒙版内取景"))
                .accessibilityLabel(appLocalized("重置蒙版内取景"))
            }
        }
        .onDisappear {
            if dragOrigin != nil || pinchOriginScale != nil {
                cancelInteraction()
            }
        }
    }

    private var framingSurface: some View {
        GeometryReader { geometry in
            let container = CGRect(origin: .zero, size: geometry.size)
            let maskRect = fittedMaskRect(in: container)
            let cornerRadius = min(maskRect.width, maskRect.height) * CGFloat(min(max(maskCornerFraction, 0), 0.5))
            let maskShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let layout = imageLayout(maskRect: maskRect)
            let isActive = dragOrigin != nil || pinchOriginScale != nil || isCoordinateEditing

            ZStack {
                EditorTheme.chrome(0.05)

                // Dimmed full frame peeking outside the mask so the user can see
                // remaining pan room in every direction.
                framingImage(layout: layout, maskRect: maskRect)
                    .opacity(0.28)
                    .allowsHitTesting(false)

                // Crisp aperture showing the exact pixels visible inside the mask.
                framingImage(layout: layout, maskRect: maskRect)
                    .mask {
                        maskShape
                            .frame(width: maskRect.width, height: maskRect.height)
                            .position(x: maskRect.midX, y: maskRect.midY)
                    }
                    .allowsHitTesting(false)

                if dragOrigin != nil {
                    // Subtle rule-of-thirds & center guides while dragging.
                    Path { path in
                        let thirdW = maskRect.width / 3
                        let thirdH = maskRect.height / 3
                        for step in 1...2 {
                            let gx = maskRect.minX + thirdW * CGFloat(step)
                            let gy = maskRect.minY + thirdH * CGFloat(step)
                            path.move(to: CGPoint(x: gx, y: maskRect.minY))
                            path.addLine(to: CGPoint(x: gx, y: maskRect.maxY))
                            path.move(to: CGPoint(x: maskRect.minX, y: gy))
                            path.addLine(to: CGPoint(x: maskRect.maxX, y: gy))
                        }
                    }
                    .stroke(Color.white.opacity(0.26), lineWidth: 0.5)
                    .mask {
                        maskShape
                            .frame(width: maskRect.width, height: maskRect.height)
                            .position(x: maskRect.midX, y: maskRect.midY)
                    }
                    .allowsHitTesting(false)

                    if snappedX || snappedY {
                        Path { path in
                            if snappedX {
                                path.move(to: CGPoint(x: maskRect.midX, y: maskRect.minY))
                                path.addLine(to: CGPoint(x: maskRect.midX, y: maskRect.maxY))
                            }
                            if snappedY {
                                path.move(to: CGPoint(x: maskRect.minX, y: maskRect.midY))
                                path.addLine(to: CGPoint(x: maskRect.maxX, y: maskRect.midY))
                            }
                        }
                        .stroke(EditorTheme.accent.opacity(0.85), lineWidth: 0.75)
                        .allowsHitTesting(false)
                    }
                }

                // Crisp mask aperture outline.
                maskShape
                    .strokeBorder(
                        isActive ? EditorTheme.accent : Color.white.opacity(0.88),
                        lineWidth: isActive ? 1.5 : 1
                    )
                    .shadow(color: .black.opacity(0.22), radius: 2, y: 0.5)
                    .frame(width: maskRect.width, height: maskRect.height)
                    .position(x: maskRect.midX, y: maskRect.midY)
                    .allowsHitTesting(false)

                if dragOrigin == nil && pinchOriginScale == nil {
                    Text(appLocalized("拖动平移 · 双指缩放"))
                        .font(.appUI(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.42), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 6)
                        .opacity(isHovered ? 1 : 0)
                        .animation(SpringMotion.hover, value: isHovered)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        EditorTheme.selectionTint.opacity(isActive ? 0.75 : isHovered ? 0.35 : 0.08),
                        lineWidth: 0.5
                    )
                    .animation(SpringMotion.hover, value: isHovered)
            }
            .background {
                EditorCanvasPinchBridge(isEnabled: !isCoordinateEditing) { event in
                    handlePinch(event)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .editorCursor(dragOrigin != nil ? .closedHand : .openHand)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        EditorDragFrameCoalescer.shared.submit {
                            if dragOrigin == nil {
                                beginInteractionIfNeeded()
                                dragOrigin = position
                            }
                            guard let origin = dragOrigin else { return }
                            let signX: Double = isMirrored ? 1 : -1
                            let travelX = max(Double(layout.excessWidth), Double(maskRect.width) * 0.35)
                            let travelY = max(Double(layout.excessHeight), Double(maskRect.height) * 0.35)
                            let rawX = clamp01(origin.x + signX * Double(value.translation.width) / travelX)
                            let rawY = clamp01(origin.y - Double(value.translation.height) / travelY)
                            let thresholdX = min(max(6.0 / travelX, 0.015), 0.05)
                            let thresholdY = min(max(6.0 / travelY, 0.015), 0.05)
                            let snapX = abs(rawX - 0.5) <= thresholdX
                            let snapY = abs(rawY - 0.5) <= thresholdY
                            snappedX = snapX
                            snappedY = snapY
                            position = NormalizedPoint(
                                x: snapX ? 0.5 : rawX,
                                y: snapY ? 0.5 : rawY
                            )
                        }
                    }
                    .onEnded { _ in
                        EditorDragFrameCoalescer.shared.flush()
                        snappedX = false
                        snappedY = false
                        if dragOrigin != nil {
                            dragOrigin = nil
                            endInteraction(actionName: positionActionName)
                        }
                    }
            )
            .onTapGesture(count: 2) {
                onReset()
            }
            .onHover { isHovered = $0 }
            .help(appLocalized("拖动画面调整蒙版内构图，双指捏合缩放，双击重置"))
        }
        .frame(height: padHeight)
    }

    @ViewBuilder
    private func framingImage(layout: ImageLayout, maskRect: CGRect) -> some View {
        Group {
            if let previewImage {
                Image(nsImage: previewImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: layout.size.width, height: layout.size.height)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [EditorTheme.chrome(0.10), EditorTheme.chrome(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    EditorSymbol("person.crop.rectangle", size: 28)
                        .foregroundStyle(EditorTheme.tertiaryText)
                }
                .frame(width: layout.size.width, height: layout.size.height)
            }
        }
        .position(x: layout.center.x, y: layout.center.y)
        // Mirror around mask aperture center, matching CameraContentFillLayout.mirrorAxisX.
        .scaleEffect(x: isMirrored ? -1 : 1, y: 1, anchor: UnitPoint(
            x: maskRect.midX / max(layout.containerSize.width, 1),
            y: maskRect.midY / max(layout.containerSize.height, 1)
        ))
    }

    private struct ImageLayout {
        let containerSize: CGSize
        let size: CGSize
        let center: CGPoint
        let excessWidth: CGFloat
        let excessHeight: CGFloat
    }

    private func fittedMaskRect(in container: CGRect) -> CGRect {
        let inset = container.insetBy(dx: 24, dy: 16)
        let safeAspect = CGFloat(min(max(maskAspectRatio.isFinite ? maskAspectRatio : 1, 0.4), 2.5))
        let widthFromHeight = inset.height * safeAspect
        if widthFromHeight <= inset.width {
            return CGRect(
                x: inset.midX - widthFromHeight / 2,
                y: inset.minY,
                width: widthFromHeight,
                height: inset.height
            )
        }
        let heightFromWidth = inset.width / safeAspect
        return CGRect(
            x: inset.minX,
            y: inset.midY - heightFromWidth / 2,
            width: inset.width,
            height: heightFromWidth
        )
    }

    private func imageLayout(maskRect: CGRect) -> ImageLayout {
        let safeSourceAspect = CGFloat(min(max(sourceAspectRatio.isFinite ? sourceAspectRatio : 16 / 9, 0.3), 3.0))
        let sourceW = safeSourceAspect
        let sourceH: CGFloat = 1
        let clampedScale = CGFloat(min(max(scale.isFinite ? scale : 1, scaleRange.lowerBound), scaleRange.upperBound))
        let cover = max(maskRect.width / sourceW, maskRect.height / sourceH)
            * CGFloat(CameraContentFill.edgeOverscanScale)
            * clampedScale
        let imgW = sourceW * cover
        let imgH = sourceH * cover
        let excessW = max(imgW - maskRect.width, 0)
        let excessH = max(imgH - maskRect.height, 0)
        let fx = CGFloat(clamp01(position.x))
        let fy = CGFloat(clamp01(position.y))
        let originX = maskRect.minX - excessW * fx
        let originY = maskRect.minY - excessH * fy
        let containerSize = CGSize(width: maskRect.midX * 2, height: maskRect.midY * 2)
        return ImageLayout(
            containerSize: containerSize,
            size: CGSize(width: imgW, height: imgH),
            center: CGPoint(x: originX + imgW / 2, y: originY + imgH / 2),
            excessWidth: excessW,
            excessHeight: excessH
        )
    }

    private func handlePinch(_ event: EditorCanvasPinchEvent) -> Bool {
        switch event {
        case .ended:
            EditorDragFrameCoalescer.shared.flush()
            if pinchOriginScale != nil {
                pinchOriginScale = nil
                endInteraction(actionName: scaleActionName)
            }
            return true
        case .cancelled:
            EditorDragFrameCoalescer.shared.flush()
            if pinchOriginScale != nil {
                pinchOriginScale = nil
                cancelInteraction()
            }
            return true
        case let .began(total), let .changed(total):
            if pinchOriginScale == nil {
                beginInteractionIfNeeded()
                pinchOriginScale = scale
            }
            guard let origin = pinchOriginScale else { return true }
            let factor = exp(total)
            guard factor.isFinite, factor > 0 else { return true }
            let nextScale = min(max(origin * factor, scaleRange.lowerBound), scaleRange.upperBound)
            EditorDragFrameCoalescer.shared.submit {
                scale = nextScale
            }
            return true
        }
    }

    private func beginInteractionIfNeeded() {
        updateEditorContinuousInteraction(
            store: editorStore,
            isEditing: true,
            commandScope: commandScope,
            actionName: positionActionName,
            onError: onError
        )
    }

    private func endInteraction(actionName: String) {
        updateEditorContinuousInteraction(
            store: editorStore,
            isEditing: false,
            commandScope: commandScope,
            actionName: actionName,
            onError: onError
        )
    }

    private func cancelInteraction() {
        dragOrigin = nil
        pinchOriginScale = nil
        snappedX = false
        snappedY = false
        editorStore.cancelInteraction()
    }

    private var isDefaultFraming: Bool {
        abs(position.x - 0.5) < 0.001
            && abs(position.y - 0.5) < 0.001
            && abs(scale - 1) < 0.005
    }

    private func clamp01(_ value: Double) -> Double {
        min(max(value.isFinite ? value : 0.5, 0), 1)
    }
}
