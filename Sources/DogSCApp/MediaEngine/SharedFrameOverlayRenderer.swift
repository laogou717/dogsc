import AppKit
import CoreImage
import Foundation
import RecorderCore

/// Lowers editor-authored overlay effects into Core Image layers. Keeping
/// these effects separate prevents the base screen/camera renderer from
/// becoming the owner of every future editor feature.
enum SharedFrameOverlayRenderer {

    nonisolated static func applyingMosaics(
        _ mosaics: [FrameMosaicScene],
        to source: CIImage
    ) -> CIImage {
        guard !mosaics.isEmpty else { return source }
        let extent = source.extent
        var result = source
        for mosaic in mosaics where mosaic.style == .blur {
            let progress = mosaic.transitionProgress
            guard progress > 0.001 else { continue }
            let normalizedRect = mosaic.sourceRect.clamped()
            let rect = CGRect(
                x: extent.minX + extent.width * normalizedRect.x,
                y: extent.minY + extent.height
                    * (1 - normalizedRect.y - normalizedRect.height),
                width: extent.width * normalizedRect.width,
                height: extent.height * normalizedRect.height
            ).intersection(extent)
            guard rect.width > 1, rect.height > 1 else { continue }
            let radius = (4 + mosaic.intensity * 44) * progress
            // A local softening box does not need a full 4K/5K Gaussian pass
            // whenever the user moves it. Spotlight is intentionally absent:
            // it belongs to the already-composited base picture, not the raw
            // screen source.
            let sampleRect = rect.insetBy(dx: -radius * 3, dy: -radius * 3)
                .intersection(extent)
            let affected = result.cropped(to: sampleRect)
                .clampedToExtent()
                .applyingFilter(
                    "CIGaussianBlur",
                    parameters: [kCIInputRadiusKey: radius]
                )
                .cropped(to: sampleRect)
            let cornerRadius = min(rect.width, rect.height) * mosaic.cornerRadius
            let mask = roundedMask(rect: rect, radius: cornerRadius)
            result = affected.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: result,
                    kCIInputMaskImageKey: mask,
                ]
            ).cropped(to: extent)
        }
        return result
    }

    /// Most of a highlighter's ink darkens the paper, leaving dark type
    /// legible. Keep a little normal ink for dark mode and black footage.
    /// Mix after the layer cache: the pixels below a held pen can still move.
    nonisolated static func marker(_ layer: CIImage, over background: CIImage) -> CIImage {
        let multiply = layer.applyingFilter("CIMultiplyBlendMode", parameters: [
            kCIInputBackgroundImageKey: background
        ])
        return multiply.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: layer.composited(over: background),
            kCIInputTimeKey: 0.16
        ])
    }

    /// Independent of the footage below it. Export and preview use exactly
    /// the same transform, border, shadow, rotation and opacity graph.
    nonisolated static func stickerLayer(
        source: CIImage,
        scene: FrameStickerScene,
        canvasRect: CGRect
    ) -> CIImage? {
        guard scene.opacity > 0.001 else { return nil }
        let normalizedSource: CIImage
        let width: Double
        var offset = CGPoint.zero
        if let ink = InkGeometry(scene.inkDesign, width: scene.width) {
            guard scene.inkProgress > 0 else { return nil }
            let ratio = canvasRect.width * scene.scale / InkGeometry.reference
            guard let raster = InkRenderer.raster(ink, progress: scene.inkProgress,
                                                  pixelsPerPoint: max(1, ratio)) else { return nil }
            normalizedSource = CIImage(cgImage: raster.image)
            width = raster.size.width * ratio
            let delta = ink.paintOffset(scene.inkProgress, rotation: scene.rotationRadians)
            offset = CGPoint(x: delta.x * ratio, y: -delta.y * ratio)
        } else {
            normalizedSource = normalized(source)
            width = max(canvasRect.width * scene.width * scene.scale, 2)
        }
        guard normalizedSource.extent.width > 0, normalizedSource.extent.height > 0 else { return nil }
        let height = width * normalizedSource.extent.height
            / normalizedSource.extent.width
        let center = CGPoint(
            x: canvasRect.width * (scene.position.x + scene.offset.x) + offset.x,
            y: canvasRect.height * (1 - scene.position.y - scene.offset.y) + offset.y
        )
        let target = CGRect(
            x: center.x - width / 2,
            y: center.y - height / 2,
            width: width,
            height: height
        )
        // The card is still allowed to extend beyond the canvas before its
        // authored rotation. Only eliminate known-transparent padding so the
        // rotation and opacity filters do not process a canvas-sized card.
        let transparent = CIImage(color: .clear).cropped(to: target)
        let scale = width / normalizedSource.extent.width
        var image = normalizedSource
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(
                translationX: target.minX,
                y: target.minY
            ))
            .cropped(to: target)
        let cornerRadius = min(
            max(scene.cornerRadius * width / 1_920, 0),
            min(width, height) / 2
        )
        let mask = roundedMask(rect: target, radius: cornerRadius)
        image = image.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: transparent,
                kCIInputMaskImageKey: mask,
            ]
        ).cropped(to: target)
        if scene.borderWidth > 0 {
            let border = max(scene.borderWidth * canvasRect.width / 1_920, 0.5)
            let outerMask = roundedMask(
                rect: target.insetBy(dx: -border, dy: -border),
                radius: cornerRadius + border
            )
            let ring = ringMask(
                outer: outerMask,
                inner: mask,
                canvasRect: canvasRect
            )
            image = image.composited(over: coloredLayer(
                color: color(scene.borderColor),
                mask: ring,
                canvasRect: canvasRect
            ))
        }
        var card = image
        if scene.shadowOpacity > 0.001 {
            let scale = canvasRect.width / 1_920
            // A title casts a shadow under its glyphs, including spaces inside
            // the line. An ordinary sticker retains its authored card shadow.
            let silhouette = scene.shadowFollowsAlpha
                ? CIImage(color: .white).cropped(to: target).applyingFilter(
                    "CIBlendWithAlphaMask", parameters: [
                        kCIInputBackgroundImageKey: CIImage(color: .black).cropped(to: target),
                        kCIInputMaskImageKey: image,
                    ])
                : mask
            let shadowMask = SharedFrameRenderer.blurredShadowMask(
                silhouette,
                radius: scene.shadowRadius * scale,
                offset: CompositionPoint(
                    x: scene.shadowOffset.x * scale,
                    y: scene.shadowOffset.y * scale
                )
            )
            let shadow = coloredLayer(
                color: color(.black, alpha: scene.shadowOpacity),
                mask: shadowMask,
                canvasRect: canvasRect
            )
            card = card.composited(over: shadow)
        }
        if abs(scene.rotationRadians) > 0.000_1 {
            // Sticker authoring uses the top-left-origin canvas convention:
            // positive angles rotate clockwise, matching SwiftUI and the
            // direct-manipulation handle. Core Image's coordinate system is
            // bottom-left-origin, so the same visible rotation needs the
            // opposite mathematical angle here.
            card = card
                .transformed(by: CGAffineTransform(
                    translationX: -center.x,
                    y: -center.y
                ))
                .transformed(by: CGAffineTransform(rotationAngle: -scene.rotationRadians))
                .transformed(by: CGAffineTransform(
                    translationX: center.x,
                    y: center.y
                ))
        }
        if scene.opacity < 0.999 {
            card = card.applyingFilter(
                "CIColorMatrix",
                parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: scene.opacity),
                ]
            )
        }
        return card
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

    private nonisolated static func color(_ value: HexColor, alpha: CGFloat = 1) -> CIColor {
        CIColor(value, alpha: alpha)
    }
}
