import CoreImage
import Foundation
import RecorderCore

/// Owns cursor sprite placement, velocity rotation, and click-effect lowering.
enum SharedFrameCursorRenderer {
    /// Project the contact point, never the bitmap. Layout sizes, press scale
    /// and click rings are already in output pixels, even for a tilted screen.
    nonisolated static func projected(_ cursor: FrameCursorScene, on screen: FrameScreenScene) -> FrameCursorScene {
        let point = cursor.layout.pointer
        guard let mapper = screen.projectedQuad.projector(from: screen.projectionRect),
              let target = mapper.project(point) else { return cursor }
        var result = cursor
        result.layout.pointer = target
        result.layout.origin.x += target.x - point.x
        result.layout.origin.y += target.y - point.y
        // The shutter follows the local tangent of the projected path.
        // Core Image expresses the angle with its vertical axis pointing up.
        if cursor.blurRadius > 0.35,
           let next = mapper.project(.init(x: point.x + cos(cursor.blurAngle),
                                           y: point.y - sin(cursor.blurAngle))) {
            result.blurAngle = atan2(target.y - next.y, next.x - target.x)
        }
        return result
    }

    nonisolated static func render(
        source: CIImage,
        scene: FrameCursorScene,
        over background: CIImage,
        canvasRect: CGRect,
        samplingBounds: CGRect? = nil
    ) -> CIImage {
        let normalizedSource = normalized(source)
        guard normalizedSource.extent.width > 0,
              normalizedSource.extent.height > 0 else { return background }
        let layout = scene.layout
        // Mouse-down press: scale the bitmap around the hotspot so the tip
        // stays on the recorded point. Click effects keep `layout` as is.
        let press = scene.pressScale
        let spriteWidth = layout.size.width * press
        let spriteHeight = layout.size.height * press
        let spriteOriginX = layout.pointer.x + (layout.origin.x - layout.pointer.x) * press
        let spriteOriginY = layout.pointer.y + (layout.origin.y - layout.pointer.y) * press
        let scaled = normalizedSource.transformed(
            by: CGAffineTransform(
                scaleX: spriteWidth / normalizedSource.extent.width,
                y: spriteHeight / normalizedSource.extent.height
            )
        )
        let placed = scaled.transformed(
            by: CGAffineTransform(
                translationX: spriteOriginX,
                y: Double(canvasRect.maxY) - spriteOriginY - spriteHeight
            )
        )
        let pointer = CGPoint(
            x: layout.pointer.x,
            y: Double(canvasRect.maxY) - layout.pointer.y
        )
        var visualCursor: CIImage
        if abs(scene.rotationRadians) > 0.000_1 {
            let rotation = CGAffineTransform(
                translationX: pointer.x,
                y: pointer.y
            )
            .rotated(by: scene.rotationRadians)
            .translatedBy(x: -pointer.x, y: -pointer.y)
            visualCursor = placed.transformed(by: rotation)
        } else {
            visualCursor = placed
        }

        if scene.blurRadius > 0.35 {
            // A short exposure, restricted to the rotated sprite. Preserve a
            // crisp core and let the motion fall off into transparent pixels.
            let pad = ceil(scene.blurRadius) + 2
            let bounds = visualCursor.extent.insetBy(dx: -pad, dy: -pad)
            let exposed = visualCursor.applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: scene.blurRadius, kCIInputAngleKey: scene.blurAngle
            ]).cropped(to: bounds)
            let sharp = SharedFrameRenderer.applyingOpacity(visualCursor, 0.34)
            visualCursor = sharp.composited(over: exposed).cropped(to: bounds)
        }
        var layer = visualCursor
        var footprint = visualCursor.extent
        if scene.isClicking {
            let progress = scene.clickPhase?.progress ?? 0.25
            let effectiveColor = scene.effectiveClickColor
            if let clickGeom = CursorRenderGeometry.clickGeometry(
                style: scene.clickStyle,
                progress: progress,
                baseHeight: layout.clickEffectHeight,
                opacityMultiplier: scene.clickOpacity,
                scaleMultiplier: scene.clickScale
            ) {
                var clickLayerAccum: CIImage?

                if scene.clickStyle == .glow {
                    let diameter = CGFloat(clickGeom.primaryDiameter)
                    let outerRect = CGRect(
                        x: pointer.x - diameter / 2,
                        y: pointer.y - diameter / 2,
                        width: diameter,
                        height: diameter
                    )
                    let r = diameter / 2
                    if let gradient = CIFilter(name: "CIRadialGradient", parameters: [
                        "inputCenter": CIVector(x: pointer.x, y: pointer.y),
                        "inputRadius0": 0.0,
                        "inputRadius1": r,
                        "inputColor0": CIColor(effectiveColor, alpha: CGFloat(clickGeom.primaryOpacity)),
                        "inputColor1": CIColor(effectiveColor, alpha: 0.0)
                    ])?.outputImage?.cropped(to: outerRect) {
                        clickLayerAccum = gradient
                        footprint = footprint.union(outerRect)
                    }
                } else {
                    // Render secondary shape first (spark dot, inner ring, or bounce bubble)
                    if clickGeom.secondaryDiameter > 0 && clickGeom.secondaryOpacity > 0.001 {
                        let secDiameter = CGFloat(clickGeom.secondaryDiameter)
                        let secOuterRect = CGRect(
                            x: pointer.x - secDiameter / 2,
                            y: pointer.y - secDiameter / 2,
                            width: secDiameter,
                            height: secDiameter
                        )
                        let secImage: CIImage
                        if clickGeom.secondaryIsFilled {
                            secImage = coloredLayer(
                                color: CIColor(effectiveColor, alpha: CGFloat(clickGeom.secondaryOpacity)),
                                mask: roundedMask(rect: secOuterRect, radius: secDiameter / 2),
                                canvasRect: canvasRect
                            )
                        } else {
                            let secInnerRect = secOuterRect.insetBy(
                                dx: CGFloat(clickGeom.secondaryLineWidth),
                                dy: CGFloat(clickGeom.secondaryLineWidth)
                            )
                            secImage = coloredLayer(
                                color: CIColor(effectiveColor, alpha: CGFloat(clickGeom.secondaryOpacity)),
                                mask: ringMask(
                                    outer: roundedMask(rect: secOuterRect, radius: secDiameter / 2),
                                    inner: roundedMask(rect: secInnerRect, radius: max(secInnerRect.width / 2, 0)),
                                    canvasRect: canvasRect
                                ),
                                canvasRect: canvasRect
                            )
                        }
                        clickLayerAccum = secImage
                        footprint = footprint.union(secOuterRect)
                    }

                    // Render accent burst dots (for burst style)
                    if clickGeom.accentSize > 0 && clickGeom.accentOpacity > 0.001 && clickGeom.accentOffset > 0 {
                        let sz = CGFloat(clickGeom.accentSize)
                        let offset = CGFloat(clickGeom.accentOffset)
                        let accentPositions = [
                            CGPoint(x: pointer.x, y: pointer.y - offset),
                            CGPoint(x: pointer.x, y: pointer.y + offset),
                            CGPoint(x: pointer.x - offset, y: pointer.y),
                            CGPoint(x: pointer.x + offset, y: pointer.y),
                        ]
                        for pos in accentPositions {
                            let dotRect = CGRect(x: pos.x - sz / 2, y: pos.y - sz / 2, width: sz, height: sz)
                            let dotImg = coloredLayer(
                                color: CIColor(effectiveColor, alpha: CGFloat(clickGeom.accentOpacity)),
                                mask: roundedMask(rect: dotRect, radius: sz / 2),
                                canvasRect: canvasRect
                            )
                            clickLayerAccum = clickLayerAccum?.composited(over: dotImg) ?? dotImg
                            footprint = footprint.union(dotRect)
                        }
                    }

                    // Render primary shape (outer ring, main pulse ring, etc.)
                    if clickGeom.primaryDiameter > 0 && clickGeom.primaryOpacity > 0.001 {
                        let diameter = CGFloat(clickGeom.primaryDiameter)
                        let outerRect = CGRect(
                            x: pointer.x - diameter / 2,
                            y: pointer.y - diameter / 2,
                            width: diameter,
                            height: diameter
                        )
                        let primaryImage: CIImage
                        if clickGeom.primaryIsFilled {
                            primaryImage = coloredLayer(
                                color: CIColor(effectiveColor, alpha: CGFloat(clickGeom.primaryOpacity)),
                                mask: roundedMask(rect: outerRect, radius: diameter / 2),
                                canvasRect: canvasRect
                            )
                        } else {
                            let innerRect = outerRect.insetBy(
                                dx: CGFloat(clickGeom.primaryLineWidth),
                                dy: CGFloat(clickGeom.primaryLineWidth)
                            )
                            primaryImage = coloredLayer(
                                color: CIColor(effectiveColor, alpha: CGFloat(clickGeom.primaryOpacity)),
                                mask: ringMask(
                                    outer: roundedMask(rect: outerRect, radius: diameter / 2),
                                    inner: roundedMask(rect: innerRect, radius: max(innerRect.width / 2, 0)),
                                    canvasRect: canvasRect
                                ),
                                canvasRect: canvasRect
                            )
                        }
                        clickLayerAccum = clickLayerAccum != nil ? primaryImage.composited(over: clickLayerAccum!) : primaryImage
                        footprint = footprint.union(outerRect)
                    }
                }

                if let clickLayerAccum {
                    layer = visualCursor.composited(over: clickLayerAccum)
                }
            } else {
                let diameter = CGFloat(layout.clickDiameter) * CGFloat(scene.clickScale)
                let outerRect = CGRect(
                    x: pointer.x - diameter / 2,
                    y: pointer.y - diameter / 2,
                    width: diameter,
                    height: diameter
                )
                let innerRect = outerRect.insetBy(
                    dx: layout.clickLineWidth,
                    dy: layout.clickLineWidth
                )
                let ring = coloredLayer(
                    color: CIColor(effectiveColor, alpha: CGFloat(scene.clickOpacity)),
                    mask: ringMask(
                        outer: roundedMask(rect: outerRect, radius: diameter / 2),
                        inner: roundedMask(rect: innerRect, radius: innerRect.width / 2),
                        canvasRect: canvasRect
                    ),
                    canvasRect: canvasRect
                )
                layer = visualCursor.composited(over: ring)
                footprint = footprint.union(outerRect)
            }
        }
        return layer.cropped(to: footprint).composited(over: background).cropped(to: samplingBounds ?? canvasRect)
    }

    private nonisolated static func normalized(_ image: CIImage) -> CIImage {
        SharedFrameRenderer.normalized(image)
    }

    private nonisolated static func roundedMask(rect: CGRect, radius: CGFloat) -> CIImage {
        SharedFrameRenderer.roundedMask(rect: rect, radius: radius)
    }

    private nonisolated static func coloredLayer(
        color: CIColor,
        mask: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        SharedFrameRenderer.coloredLayer(color: color, mask: mask, canvasRect: canvasRect)
    }

    private nonisolated static func ringMask(
        outer: CIImage,
        inner: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        SharedFrameRenderer.ringMask(outer: outer, inner: inner, canvasRect: canvasRect)
    }
}
