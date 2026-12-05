import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import RecorderCore

/// Pattern tiles are immutable Core Image recipes shared by preview and export.
/// Only the affine phase changes during playback, so recreating a CGContext and
/// CGImage for every display tick would waste the preview frame budget.
private final class BackgroundPatternTileCache: @unchecked Sendable {
    private let storage: NSCache<NSString, CIImage> = {
        let cache = NSCache<NSString, CIImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 64 * 1_024 * 1_024
        return cache
    }()

    func image(for key: NSString, create: () -> CIImage?) -> CIImage? {
        if let cached = storage.object(forKey: key) { return cached }
        guard let created = create() else { return nil }
        let cost = max(Int(created.extent.width * created.extent.height * 4), 1)
        storage.setObject(created, forKey: key, cost: cost)
        return created
    }
}

extension SharedFrameRenderer {
    private static let backgroundPatternTileCache = BackgroundPatternTileCache()
    private nonisolated static func patternImage(
        preset: BackgroundPatternPreset,
        canvasRect: CGRect,
        scale patternScale: Double = 1.0,
        opacity patternOpacity: Double = 1.0
    ) -> CIImage {
        tiledPatternImage(
            preset: preset,
            canvasRect: canvasRect,
            scale: patternScale,
            opacity: patternOpacity,
            translation: .zero
        )
    }

    /// A pattern's authored size is relative to the canvas short edge. At 1x
    /// the pattern intentionally matches the former 0.5x density, leaving a
    /// useful smaller range below the default without changing preview/export
    /// density.
    private nonisolated static func patternTileSize(
        preset: BackgroundPatternPreset,
        canvasRect: CGRect,
        scale patternScale: Double
    ) -> CGFloat {
        let shortEdge = max(min(canvasRect.width, canvasRect.height), 2)
        let baseFraction: CGFloat = switch preset {
        case .obsidianGrid: 0.0425
        case .engineeringWhiteGrid: 0.040
        case .midnightDots: 0.032
        case .architecturalDots: 0.030
        case .isometricMesh: 0.050
        }
        return max(shortEdge * baseFraction * CGFloat(patternScale), 9)
    }

    private nonisolated static func tiledPatternImage(
        preset: BackgroundPatternPreset,
        canvasRect: CGRect,
        scale patternScale: Double,
        opacity patternOpacity: Double,
        translation: CGPoint
    ) -> CIImage {
        let palette = patternPalette(for: preset)
        let background = CIImage(
            color: CIColor(cgColor: palette.background.cgColor)
        ).cropped(to: canvasRect)
        let requestedSize = patternTileSize(
            preset: preset,
            canvasRect: canvasRect,
            scale: patternScale
        )
        let tileSize = (requestedSize * 2).rounded() / 2
        let opacity = (min(max(patternOpacity, 0), 1) * 100).rounded() / 100
        guard opacity > 0 else { return background }
        let key = "\(preset.rawValue)|\(tileSize)|\(opacity)" as NSString
        guard let tile = backgroundPatternTileCache.image(for: key, create: {
            makePatternTile(preset: preset, tileSize: tileSize, opacity: opacity)
        }) else {
            return background
        }
        // Only the transparent line/dot overlay is tiled. Tiling an opaque
        // white tile lets Core Image sample the tile boundary during scaling,
        // which creates false grid seams in dot-only presets and leaves those
        // seams visible even when pattern opacity is reduced.
        let overlay = tile.applyingFilter(
            "CIAffineTile",
            parameters: [
                kCIInputTransformKey: CGAffineTransform(
                    translationX: translation.x,
                    y: translation.y
                ),
            ]
        ).cropped(to: canvasRect)
        return overlay.composited(over: background)
    }

    private nonisolated static func patternPalette(
        for preset: BackgroundPatternPreset
    ) -> (background: NSColor, stroke: NSColor?, dot: NSColor?) {
        switch preset {
        case .obsidianGrid:
            return (
                NSColor(white: 0.060, alpha: 1),
                NSColor(white: 0.24, alpha: 1),
                nil
            )
        case .engineeringWhiteGrid:
            return (
                NSColor(white: 0.970, alpha: 1),
                NSColor(white: 0.79, alpha: 1),
                nil
            )
        case .midnightDots:
            return (
                NSColor(white: 0.065, alpha: 1),
                nil,
                NSColor(red: 0.76, green: 0.68, blue: 0.54, alpha: 0.90)
            )
        case .architecturalDots:
            return (
                NSColor(white: 0.975, alpha: 1),
                nil,
                NSColor(white: 0.58, alpha: 0.75)
            )
        case .isometricMesh:
            return (
                NSColor(white: 0.075, alpha: 1),
                NSColor(red: 0.31, green: 0.29, blue: 0.26, alpha: 1),
                nil
            )
        }
    }

    private nonisolated static func makePatternTile(
        preset: BackgroundPatternPreset,
        tileSize: CGFloat,
        opacity: Double
    ) -> CIImage? {
        let palette = patternPalette(for: preset)

        let renderScale: CGFloat = 2
        let pixelTileSize = max(Int(ceil(tileSize * renderScale)), 2)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelTileSize,
            height: pixelTileSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelTileSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.scaleBy(x: renderScale, y: renderScale)
        context.clear(CGRect(x: 0, y: 0, width: tileSize, height: tileSize))

        let lineWidth = max(tileSize * 0.008, 0.75)
        if let strokeColor = palette.stroke {
            context.setStrokeColor(
                strokeColor.withAlphaComponent(
                    strokeColor.alphaComponent * CGFloat(opacity)
                ).cgColor
            )
            context.setLineWidth(lineWidth)
            if preset == .isometricMesh {
                context.move(to: CGPoint(x: 0, y: 0))
                context.addLine(to: CGPoint(x: tileSize, y: tileSize))
                context.move(to: CGPoint(x: 0, y: tileSize))
                context.addLine(to: CGPoint(x: tileSize, y: 0))
                context.strokePath()
            } else {
                let inset = lineWidth / 2
                context.stroke(CGRect(
                    x: inset,
                    y: inset,
                    width: max(tileSize - lineWidth, 1),
                    height: max(tileSize - lineWidth, 1)
                ))
            }
        }

        if let dotColor = palette.dot {
            context.setFillColor(
                dotColor.withAlphaComponent(
                    dotColor.alphaComponent * CGFloat(opacity)
                ).cgColor
            )
            let fraction: CGFloat = preset == .midnightDots
                || preset == .architecturalDots ? 0.026 : 0.014
            let radius = max(tileSize * fraction, 0.8)
            context.fillEllipse(in: CGRect(
                x: tileSize / 2 - radius,
                y: tileSize / 2 - radius,
                width: radius * 2,
                height: radius * 2
            ))
        }

        guard let cgImage = context.makeImage() else { return nil }
        return CIImage(cgImage: cgImage).transformed(
            by: CGAffineTransform(scaleX: 1 / renderScale, y: 1 / renderScale)
        )
    }

    private nonisolated static func dynamicFlowImage(
        preset: DynamicBackgroundPreset,
        canvasRect: CGRect,
        scale patternScale: Double = 1.0,
        opacity patternOpacity: Double = 1.0,
        time: Double
    ) -> CIImage {
        switch preset {
        case .cyberDriftGrid:
            let tileSize = patternTileSize(
                preset: .obsidianGrid,
                canvasRect: canvasRect,
                scale: patternScale
            )
            let movedGrid = tiledPatternImage(
                preset: .obsidianGrid,
                canvasRect: canvasRect,
                scale: patternScale,
                opacity: patternOpacity,
                translation: CGPoint(
                    x: (time * tileSize * 0.10).truncatingRemainder(dividingBy: tileSize),
                    y: (time * tileSize * 0.065).truncatingRemainder(dividingBy: tileSize)
                )
            )
            let glowAlpha = 0.85 * CGFloat(patternOpacity)
            let glow = CIFilter(
                name: "CIRadialGradient",
                parameters: [
                    "inputCenter": CIVector(
                        x: canvasRect.midX + sin(time * 0.4) * canvasRect.width * 0.08,
                        y: canvasRect.midY + cos(time * 0.4) * canvasRect.height * 0.08
                    ),
                    "inputRadius0": max(canvasRect.width, canvasRect.height) * 0.05,
                    "inputRadius1": max(canvasRect.width, canvasRect.height) * 0.70,
                    "inputColor0": CIColor(red: 0.31, green: 0.22, blue: 0.11, alpha: glowAlpha),
                    "inputColor1": CIColor(red: 0.045, green: 0.042, blue: 0.038, alpha: 1),
                ]
            )?.outputImage?.cropped(to: canvasRect)
            if let glow {
                return movedGrid.composited(over: glow)
            }
            return movedGrid
        case .starfieldDots:
            let tileSize = patternTileSize(
                preset: .midnightDots,
                canvasRect: canvasRect,
                scale: patternScale
            )
            return tiledPatternImage(
                preset: .midnightDots,
                canvasRect: canvasRect,
                scale: patternScale,
                opacity: patternOpacity,
                translation: CGPoint(
                    x: (time * tileSize * 0.07).truncatingRemainder(dividingBy: tileSize),
                    y: (time * tileSize * 0.04).truncatingRemainder(dividingBy: tileSize)
                )
            )
        case .auroraFluid:
            let alpha = CGFloat(min(max(patternOpacity, 0), 1))
            let shortEdge = min(canvasRect.width, canvasRect.height)
            let base = CIFilter(
                name: "CILinearGradient",
                parameters: [
                    "inputPoint0": CIVector(x: canvasRect.minX, y: canvasRect.minY),
                    "inputPoint1": CIVector(x: canvasRect.maxX, y: canvasRect.maxY),
                    "inputColor0": CIColor(red: 0.025, green: 0.085, blue: 0.20),
                    "inputColor1": CIColor(red: 0.015, green: 0.028, blue: 0.075),
                ]
            )?.outputImage?.cropped(to: canvasRect)
                ?? CIImage(color: CIColor(red: 0.015, green: 0.028, blue: 0.075))
                    .cropped(to: canvasRect)

            let phases: [(Double, Double, CGFloat, CIColor)] = [
                (0.19, 0.27, 0.56, CIColor(red: 0.08, green: 0.42, blue: 0.96, alpha: 0.82 * alpha)),
                (0.14, 0.22, 0.42, CIColor(red: 0.08, green: 0.83, blue: 0.96, alpha: 0.62 * alpha)),
                (0.11, 0.17, 0.32, CIColor(red: 0.90, green: 0.97, blue: 1.00, alpha: 0.70 * alpha)),
            ]
            return phases.enumerated().reduce(base) { image, entry in
                let (index, phase) = entry
                let offset = Double(index) * 2.18
                let center = CIVector(
                    x: canvasRect.midX
                        + cos(time * phase.0 + offset) * canvasRect.width * 0.36,
                    y: canvasRect.midY
                        + sin(time * phase.1 + offset * 0.73) * canvasRect.height * 0.34
                )
                let radius = shortEdge * phase.2 * CGFloat(patternScale)
                guard let blob = CIFilter(
                    name: "CIGaussianGradient",
                    parameters: [
                        "inputCenter": center,
                        "inputColor0": phase.3,
                        "inputColor1": CIColor.clear,
                        "inputRadius": radius,
                    ]
                )?.outputImage?.cropped(to: canvasRect) else { return image }
                return blob.composited(over: image)
            }
        }
    }

    nonisolated static func backgroundImage(
        scene: FrameBackgroundScene,
        canvasRect: CGRect,
        wallpaperSource: CIImage?,
        time: Double = 0
    ) -> CIImage {
        if scene.source.usesWallpaperMedia, let wallpaperSource {
            let normalizedSource = normalized(wallpaperSource)
            let scale = max(
                canvasRect.width / max(normalizedSource.extent.width, 1),
                canvasRect.height / max(normalizedSource.extent.height, 1)
            )
            let scaled = normalizedSource.transformed(
                by: CGAffineTransform(scaleX: scale, y: scale)
            )
            var background = scaled
                .transformed(
                    by: CGAffineTransform(
                        translationX: canvasRect.midX - scaled.extent.midX,
                        y: canvasRect.midY - scaled.extent.midY
                    )
                )
                .cropped(to: canvasRect)
            if scene.blurRadius > 0 {
                background = background
                    .clampedToExtent()
                    .applyingFilter(
                        "CIGaussianBlur",
                        parameters: [kCIInputRadiusKey: scene.blurRadius]
                    )
                    .cropped(to: canvasRect)
            }
            return background
        }

        switch scene.source {
        case let .pattern(preset):
            return patternImage(preset: preset, canvasRect: canvasRect, scale: scene.patternScale, opacity: scene.patternOpacity)
        case let .dynamicFlow(preset):
            return dynamicFlowImage(preset: preset, canvasRect: canvasRect, scale: scene.patternScale, opacity: scene.patternOpacity, time: time)
        case .projectImage, .systemImage, .projectVideo, .systemVideo:
            let defaultColor = CIColor(.defaultBackground)
            return CIImage(color: defaultColor).cropped(to: canvasRect)
        }
    }
}
