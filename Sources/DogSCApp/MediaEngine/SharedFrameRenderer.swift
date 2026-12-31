import AppKit
import CoreImage
import CoreText
import CoreImage.CIFilterBuiltins
import Foundation
import RecorderCore
import SwiftUI

struct SharedFrameRenderResources: @unchecked Sendable {
    var screen: CIImage
    var camera: CIImage?
    var cameraBeauty: CameraBeautyFrame?
    var wallpaper: CIImage?
    var cursor: CIImage?
    var stickers: [String: CIImage]
    var animations: [UUID: CIImage]
    var opaqueAnimations: Set<UUID> = []
    var videos: [UUID: CIImage] = [:]
    var opaqueVideos: Set<UUID> = []
    var insertedMotion: CIImage?
    var insertedImage: CIImage?
    var timedStickers: [UUID: CIImage] = [:]
    var preparedStickers: [UUID: CIImage] = [:]
    var preparedBackground: CIImage?

    init(
        screen: CIImage,
        camera: CIImage? = nil,
        wallpaper: CIImage? = nil,
        cursor: CIImage? = nil,
        stickers: [String: CIImage] = [:],
        animations: [UUID: CIImage] = [:],
        preparedBackground: CIImage? = nil
    ) {
        self.screen = screen
        self.camera = camera
        self.wallpaper = wallpaper
        self.cursor = cursor
        self.stickers = stickers
        self.animations = animations
        self.preparedBackground = preparedBackground
    }
}

enum SharedFrameRenderer {
    nonisolated static func render(
        scene: FrameScene,
        resources: SharedFrameRenderResources,
        over background: CIImage?
    ) -> CIImage {
        let canvasRect = CGRect(
            x: 0,
            y: 0,
            width: max(scene.canvasSize.width, 2),
            height: max(scene.canvasSize.height, 2)
        )
        var result = background
            ?? resources.preparedBackground
            ?? backgroundImage(
                scene: scene.background,
                canvasRect: canvasRect,
                wallpaperSource: resources.wallpaper,
                time: scene.time
            )

        let hasAttachedCursor = scene.layerOrder.contains(.cursor)
            && scene.cursor?.attachment == .screen
            && resources.cursor != nil
        let projected = !isIdentityProjection(scene.screen)
        let cursorInScreen = hasAttachedCursor && (projected || scene.screen.texture != .none)
        let screenSuppression = scene.stickerBackdrop.screenSuppression
        let cameraSuppression = scene.stickerBackdrop.cameraSuppression
        let screenVisibility = (1 - min(max(screenSuppression, 0), 1))
            * scene.screen.opacity
        let cameraVisibility = 1 - min(max(cameraSuppression, 0), 1)

        let transparent = CIImage(color: .clear).cropped(to: canvasRect)
        var drewOverlayLayers = false
        var resources = resources
        if scene.insertedImage != nil, let image = resources.insertedImage {
            resources.screen = image
        }
        if scene.insertedMotion != nil {
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: resources.screen.extent)
            if let motion = resources.insertedMotion, motion.extent.width > 0, motion.extent.height > 0 {
                let placed = motion.transformed(by: CGAffineTransform(translationX: -motion.extent.minX, y: -motion.extent.minY))
                resources.screen = placed.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0))).cropped(to: placed.extent)
            } else {
                resources.screen = black
            }
        }
        let cameraOwner = scene.camera?.insetVideoID ?? scene.camera?.coveringVideoID ?? scene.animations.last(where: \.hostsCamera)?.id
        let cameraBeforeOwner = scene.cameraBeforeVisualOverlays
        func camera(over base: CIImage) -> CIImage {
            guard cameraVisibility > 0.001 else { return base }
            guard let cameraScene = scene.camera,
                  cameraScene.opacity > 0,
                  let cameraImage = resources.camera else { return base }
            var cameraLayer = renderCamera(
                source: cameraImage,
                scene: cameraScene,
                tracking: resources.cameraBeauty,
                over: transparent,
                canvasRect: canvasRect
            )
            let cameraBlur = scene.stickers.isEmpty ? 0 : scene.stickerBackdrop.cameraBlur
            if cameraBlur > 0.01 {
                cameraLayer = Self.fastGaussianBlur(cameraLayer, radius: cameraBlur, extent: canvasRect)
            }
            let visibleCamera = applyingOpacity(cameraLayer, cameraVisibility)
            return visibleCamera.composited(over: base).cropped(to: canvasRect)
        }
        for role in scene.layerOrder where role != .background {
            switch role {
            case .background:
                break
            case .screen:
                guard screenVisibility > 0.001 else { continue }
                let samplingBounds = ScreenOpticsRenderer.samplingBounds(canvasRect, screen: scene.screen)
                guard var renderedScreen = renderScreen(
                    source: resources.screen,
                    scene: scene.screen,
                    canvasRect: canvasRect,
                    samplingBounds: samplingBounds
                ) else { return result }
                if cursorInScreen, let cursor = scene.cursor, let source = resources.cursor {
                    renderedScreen = SharedFrameCursorRenderer.render(
                        source: source,
                        scene: projected ? SharedFrameCursorRenderer.projected(cursor, on: scene.screen) : cursor,
                        over: renderedScreen,
                        canvasRect: canvasRect,
                        samplingBounds: samplingBounds
                    )
                }
                let canvas = applyingOpacity(
                    Self.lensImage(renderedScreen, screen: scene.screen, extent: canvasRect, time: scene.time),
                    screenVisibility
                ).composited(over: result).cropped(to: canvasRect)
                result = canvasDepth(canvas, screen: scene.screen, extent: canvasRect)
            case .cursor:
                if cursorInScreen { continue }
                guard screenVisibility > 0.001 else { continue }
                guard let cursorScene = scene.cursor,
                      let cursorImage = resources.cursor else { continue }
                let cursorLayer = SharedFrameCursorRenderer.render(
                    source: cursorImage,
                    scene: cursorScene,
                    over: transparent,
                    canvasRect: canvasRect
                )
                result = applyingOpacity(
                    cursorLayer,
                    screenVisibility
                ).composited(over: result).cropped(to: canvasRect)
            case .spotlight:
                guard screenVisibility > 0.001 else { continue }
                result = applyingSpotlights(
                    scene.screen.mosaics,
                    source: resources.screen,
                    screen: scene.screen,
                    to: result,
                    canvasRect: canvasRect
                )
            case .camera:
                if cameraOwner == nil { result = camera(over: result) }
            case .stickers, .videos, .animations:
                guard !drewOverlayLayers else { continue }
                drewOverlayLayers = true
                if !scene.stickers.isEmpty {
                    let baseBlur = scene.stickerBackdrop.screenBlur
                        * (1 - min(max(screenSuppression, 0), 1))
                    if baseBlur > 0.01 {
                        result = Self.fastGaussianBlur(result, radius: baseBlur, extent: canvasRect)
                    }
                }
                let mainPicture = result
                enum Item { case video(FrameVideoScene), sticker(FrameStickerScene), animation(FrameAnimationScene) }
                let items: [(layer: Int, rank: Int, id: UUID, item: Item)] =
                    scene.videos.map { ($0.layerIndex, 0, $0.id, .video($0)) }
                    + scene.stickers.map { ($0.layerIndex, 1, $0.id, .sticker($0)) }
                    + scene.animations.map { ($0.layerIndex, 2, $0.id, .animation($0)) }
                for entry in items.sorted(by: { $0.layer == $1.layer ? $0.rank < $1.rank : $0.layer < $1.layer }) {
                    let ownsCamera = entry.id == cameraOwner
                    if ownsCamera && cameraBeforeOwner { result = camera(over: result) }
                    defer {
                        if ownsCamera && !cameraBeforeOwner { result = camera(over: result) }
                    }
                    switch entry.item {
                    case let .sticker(sticker):
                        guard let source = resources.timedStickers[sticker.id] ?? resources.stickers[sticker.relativePath],
                              let layer = resources.preparedStickers[sticker.id] ?? SharedFrameOverlayRenderer.stickerLayer(
                                source: source, scene: sticker, canvasRect: canvasRect) else { continue }
                        result = layer.composited(over: result).cropped(to: canvasRect)
                    case let .video(video):
                        guard let source = resources.videos[video.id],
                              source.extent.width > 0, source.extent.height > 0 else { continue }
                        let size = CGSize(width: canvasRect.width * CGFloat(video.width),
                                          height: canvasRect.width * CGFloat(video.width) * CGFloat(video.aspect))
                        let center = CGPoint(x: canvasRect.minX + canvasRect.width * CGFloat(video.position.x),
                                             y: canvasRect.maxY - canvasRect.height * CGFloat(video.position.y))
                        let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                           width: size.width, height: size.height)
                        guard let fill = CameraContentFill.layout(
                            sourceWidth: source.extent.width, sourceHeight: source.extent.height,
                            target: CompositionRect(x: 0, y: 0, width: frame.width, height: frame.height),
                            focus: video.contentPosition, contentScale: video.contentScale, overscan: 1
                        ), let crop = cameraSourceCropRect(sourceExtent: source.extent, layout: fill) else { continue }
                        let covers = resources.opaqueVideos.contains(video.id)
                            && coversCanvas(video, placed: frame, canvas: canvasRect)
                        var placed = (covers ? source.clampedToExtent() : source)
                            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                            .transformed(by: CGAffineTransform(scaleX: frame.width / crop.width, y: frame.height / crop.height))
                            .transformed(by: CGAffineTransform(translationX: frame.minX, y: frame.minY))
                            .cropped(to: frame)
                        if video.maskRadiusFraction > 0 {
                            let radius = min(frame.width, frame.height) * video.maskRadiusFraction
                            placed = placed.applyingFilter("CIBlendWithMask", parameters: [
                                kCIInputMaskImageKey: roundedMask(rect: frame, radius: radius),
                                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: frame)
                            ])
                        }
                        result = covers ? placed.cropped(to: canvasRect)
                            : applyingOpacity(placed, video.opacity).composited(over: result).cropped(to: canvasRect)
                    case let .animation(animation):
                        guard let source = resources.animations[animation.id],
                              source.extent.width > 0, source.extent.height > 0 else { continue }
                        let placed = placedAnimation(source, animation: animation, canvasRect: canvasRect)
                        var graphic = placed
                        if let inset = animation.mainTrackInset, screenVisibility > 0.001 {
                            let presenter = renderCamera(
                                source: mainPicture, scene: inset.frame, tracking: nil,
                                over: transparent, canvasRect: canvasRect)
                            graphic = inset.aboveGraphics
                                ? presenter.composited(over: placed) : placed.composited(over: presenter)
                        }
                        graphic = applyingOpacity(graphic, animation.opacity)
                        if let matte = animation.movingMatte, let camera = scene.camera, resources.camera != nil {
                            graphic = movingMatte(graphic, matte: matte, canvas: canvasRect,
                                                  cameraOpacity: camera.opacity * cameraVisibility)
                        }
                        if resources.opaqueAnimations.contains(animation.id),
                           coversCanvas(animation, placed: placed.extent, canvas: canvasRect) {
                            result = graphic.clampedToExtent().cropped(to: canvasRect)
                        } else {
                            result = graphic.composited(over: result).cropped(to: canvasRect)
                        }
                    }
                }
            case .subtitles:
                break
            }
        }
        if let opening = scene.screen.opening {
            result = renderOpening(result, opening, extent: canvasRect)
        }
        let visibleSubtitle = scene.layerOrder.contains(.subtitles) ? scene.subtitle : nil
        if let hint = scene.keyboardHint,
           let image = KeyboardHintRasterizer.image(for: hint, canvas: canvasRect, subtitle: visibleSubtitle) {
            result = floatingKeycap(image, opacity: hint.opacity, backgroundOpacity: hint.style.backgroundOpacity,
                                    over: result, canvas: canvasRect)
        }
        return applyingSubtitle(visibleSubtitle, to: result, canvasRect: canvasRect)
    }

    nonisolated static func applyingSubtitle(_ subtitle: FrameSubtitleScene?, to base: CIImage,
                                            canvasRect: CGRect) -> CIImage {
        guard let subtitle, let image = SubtitleRasterizer.image(for: subtitle, canvasRect: canvasRect)
        else { return base.cropped(to: canvasRect) }
        return image.composited(over: base).cropped(to: canvasRect)
    }

    nonisolated static func floatingKeycap(_ image: CIImage, opacity: Double,
                                          backgroundOpacity: Double = KeyboardHintStyle.defaultBackgroundOpacity,
                                          over background: CIImage, canvas: CGRect) -> CIImage {
        let rect = image.extent
        let height = rect.height
        let radius = 0.18 * height
        let sample = rect.insetBy(dx: -radius * 2, dy: -radius * 2).integral.intersection(canvas)
        guard !sample.isEmpty else { return background }
        var plate = image
        if backgroundOpacity > 0 && backgroundOpacity < 1 {
            let mask = CIFilter.roundedRectangleGenerator()
            mask.extent = rect
            mask.radius = Float(height / 2)
            mask.color = .white
            let blurred = fastGaussianBlur(background.cropped(to: sample), radius: radius, extent: rect)
            let amount = min(1, backgroundOpacity / KeyboardHintStyle.defaultBackgroundOpacity)
            let patch = amount == 1 ? blurred : applyingOpacity(blurred, amount).composited(over: background.cropped(to: rect))
            if let aperture = mask.outputImage {
                let glass = patch.applyingFilter("CILinearToSRGBToneCurve")
                    .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: aperture.cropped(to: rect)])
                plate = image.applyingFilter("CILinearToSRGBToneCurve").composited(over: glass)
                    .applyingFilter("CISRGBToneCurveToLinear")
            }
        }
        let shade = blurredShadowMask(alphaMask(image), radius: 0.13 * height,
                                      offset: .init(x: 0, y: 0.08 * height))
        let shadow = coloredLayer(color: CIColor(red: 0.04, green: 0.11, blue: 0.21, alpha: 0.14),
                                  mask: shade, canvasRect: canvas)
        let keycap = plate.composited(over: shadow)
        return applyingOpacity(keycap, opacity).composited(over: background)
    }

    nonisolated static func placedAnimation(_ source: CIImage, animation: FrameAnimationScene, canvasRect: CGRect) -> CIImage {
        let targetWidth = canvasRect.width * CGFloat(animation.width)
        let scale = targetWidth / source.extent.width
        let size = CGSize(width: targetWidth, height: source.extent.height * scale)
        let center = CGPoint(x: canvasRect.minX + canvasRect.width * CGFloat(animation.position.x),
                             y: canvasRect.maxY - canvasRect.height * CGFloat(animation.position.y))
        return source
            .transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    nonisolated static func coversCanvas(_ video: FrameVideoScene, placed: CGRect, canvas: CGRect) -> Bool {
        video.opacity == 1 && video.maskRadiusFraction == 0 && placed.contains(canvas)
    }

    nonisolated static func coversCanvas(_ animation: FrameAnimationScene, placed: CGRect, canvas: CGRect) -> Bool {
        guard animation.opacity == 1, !animation.hostsCamera, animation.movingMatte == nil,
              animation.width >= 1 else { return false }
        return placed.contains(canvas.insetBy(dx: 0.5, dy: 0.5))
    }

    private nonisolated static func movingMatte(
        _ graphic: CIImage, matte: FrameAnimationScene.MovingMatte, canvas: CGRect, cameraOpacity: Double
    ) -> CIImage {
        let source = coreImageRect(from: matte.aperture, canvasHeight: canvas.height)
        let target = coreImageRect(from: matte.presented, canvasHeight: canvas.height)
        guard !source.isEmpty, !target.isEmpty else { return graphic }
        let transform = CGAffineTransform(translationX: target.minX, y: target.minY)
            .scaledBy(x: target.width / source.width, y: target.height / source.height)
            .translatedBy(x: -source.minX, y: -source.minY)
        let moved = graphic.clampedToExtent().transformed(by: transform).cropped(to: graphic.extent)
        let mask = CIFilter.roundedRectangleGenerator()
        mask.extent = target
        mask.radius = Float(min(matte.cornerRadius, min(target.width, target.height) / 2))
        mask.color = CIColor(red: 1, green: 1, blue: 1, alpha: matte.reveal * cameraOpacity)
        guard let aperture = mask.outputImage else { return moved }
        return moved.applyingFilter("CISourceOutCompositing",
                                    parameters: [kCIInputBackgroundImageKey: aperture.cropped(to: target)])
    }

    nonisolated static func applyingOpacity(
        _ image: CIImage,
        _ opacity: Double
    ) -> CIImage {
        let alpha = min(max(opacity, 0), 1)
        guard alpha < 0.999 else { return image }
        return image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
            ]
        )
    }

    private nonisolated static func applyingSpotlights(
        _ mosaics: [FrameMosaicScene],
        source: CIImage,
        screen: FrameScreenScene,
        to base: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        let spotlights = mosaics.filter {
            $0.style == .spotlight && $0.transitionProgress > 0.001
        }
        guard !spotlights.isEmpty else { return base }

        let normalizedSource = normalized(source)
        let sourceExtent = normalizedSource.extent
        let cropRect = sourceCropRect(
            sourceExtent: sourceExtent,
            crop: screen.sourceCrop
        )
        guard cropRect.width > 1, cropRect.height > 1 else { return base }

        let baseRect = coreImageRect(
            from: screen.baseRect,
            canvasHeight: canvasRect.height
        )
        let finalRect = coreImageRect(
            from: screen.finalRect,
            canvasHeight: canvasRect.height
        )
        guard baseRect.width > 0, baseRect.height > 0,
              finalRect.width > 0, finalRect.height > 0 else { return base }

        let fitScale = min(
            baseRect.width / cropRect.width,
            baseRect.height / cropRect.height
        )
        let zoomScale = finalRect.width / baseRect.width
        let finalScale = fitScale * zoomScale
        guard finalScale.isFinite, finalScale > 0 else { return base }
        let placedCropRect = CGRect(
            x: finalRect.midX - cropRect.width * finalScale / 2,
            y: finalRect.midY - cropRect.height * finalScale / 2,
            width: cropRect.width * finalScale,
            height: cropRect.height * finalScale
        )

        let visibleScreenMask: CIImage = switch screen.decoration {
        case .none:
            roundedMask(rect: finalRect, radius: screen.cornerRadius)
        case let .chrome(chrome):
            chrome.contentCornerRadius > 0
                ? roundedMask(rect: finalRect, radius: chrome.contentCornerRadius)
                : CIImage(color: .white).cropped(to: finalRect)
        }
        let identityProjection = isIdentityProjection(screen)
        let projectionRect = coreImageRect(
            from: screen.projectionRect,
            canvasHeight: canvasRect.height
        )
        let mapping = identityProjection
            ? nil
            : projectionMapping(
                projectedQuad: screen.projectedQuad,
                canvasHeight: canvasRect.height
            )
        let samplingBounds = ScreenOpticsRenderer.samplingBounds(canvasRect, screen: screen)
        var focusMask = CIImage(color: .clear).cropped(to: samplingBounds)
        var hasVisibleFocus = false

        for spotlight in spotlights {
            let normalizedRect = spotlight.sourceRect.clamped()
            let authoredRect = CGRect(
                x: sourceExtent.minX + sourceExtent.width * normalizedRect.x,
                y: sourceExtent.minY + sourceExtent.height
                    * (1 - normalizedRect.y - normalizedRect.height),
                width: sourceExtent.width * normalizedRect.width,
                height: sourceExtent.height * normalizedRect.height
            )
            let visibleRect = authoredRect.intersection(cropRect)
            guard !visibleRect.isNull,
                  visibleRect.width > 1,
                  visibleRect.height > 1 else { continue }

            let authoredRadius = min(authoredRect.width, authoredRect.height)
                * spotlight.cornerRadius
            let sourceMask = roundedMask(
                rect: authoredRect,
                radius: authoredRadius
            )
            let placedMask = sourceMask
                .cropped(to: cropRect)
                .transformed(by: CGAffineTransform(
                    translationX: -cropRect.minX,
                    y: -cropRect.minY
                ))
                .transformed(by: CGAffineTransform(
                    scaleX: finalScale,
                    y: finalScale
                ))
                .transformed(by: CGAffineTransform(
                    translationX: placedCropRect.minX,
                    y: placedCropRect.minY
                ))
            let maskExtent = placedMask.extent.intersection(finalRect)
            guard !maskExtent.isNull,
                  maskExtent.width > 0,
                  maskExtent.height > 0 else { continue }
            let clippedMask = placedMask.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear)
                        .cropped(to: maskExtent),
                    kCIInputMaskImageKey: visibleScreenMask,
                ]
            ).cropped(to: maskExtent)
            let outputMask: CIImage
            if identityProjection {
                outputMask = clippedMask
            } else if let projected = perspectiveTransform(
                clippedMask,
                sourceRect: projectionRect,
                contentExtent: clippedMask.extent,
                mapping: mapping
            ) {
                outputMask = projected
            } else {
                continue
            }
            focusMask = outputMask
                .composited(over: focusMask)
                .cropped(to: samplingBounds)
            hasVisibleFocus = true
        }
        guard hasVisibleFocus else { return base }

        let dimming = spotlights.map {
            $0.spotlightDimming * $0.transitionProgress
        }.max() ?? 0
        guard dimming > 0.001 else { return base }
        let dimmedOutside = CIImage(
            color: CIColor(red: 0, green: 0, blue: 0, alpha: dimming)
        )
        .cropped(to: canvasRect)
        .composited(over: base)
        .cropped(to: canvasRect)
        return base.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: dimmedOutside,
                kCIInputMaskImageKey: ScreenOpticsRenderer.spotlight(focusMask, extent: canvasRect, screen: screen),
            ]
        ).cropped(to: canvasRect)
    }

    nonisolated static func coreImageRect(
        from rect: CompositionRect,
        canvasHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: rect.x,
            y: Double(canvasHeight) - rect.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    nonisolated static func sourceCropRect(
        sourceExtent: CGRect,
        crop: NormalizedCrop
    ) -> CGRect {
        let safeCrop = crop.clamped()
        return CGRect(
            x: sourceExtent.width * safeCrop.x,
            y: sourceExtent.height * (1 - safeCrop.y - safeCrop.height),
            width: sourceExtent.width * safeCrop.width,
            height: sourceExtent.height * safeCrop.height
        ).intersection(sourceExtent)
    }

    private static let lensComposite = CIColorKernel(source: """
        kernel vec4 lensComposite(__sample original, __sample filtered, vec2 focus,
                                  vec2 inverseSize, float vignette) {
            vec3 rgb = filtered.rgb * (original.a / max(filtered.a, 0.00001));
            if (filtered.a < 0.00001) rgb = original.rgb;
            vec2 offset = (destCoord() - focus) * inverseSize;
            float falloff = smoothstep(0.14, 0.74, length(offset));
            return vec4(rgb * (1.0 - vignette * 0.82 * falloff), original.a);
        }
        """)

    nonisolated static func lensImage(_ input: CIImage, screen: FrameScreenScene, extent: CGRect, time: Double = 0) -> CIImage {
        let pan = hypot(screen.motionBlur.x, screen.motionBlur.y)
        guard screen.texture != .none || screen.exposure != nil || pan > 0.35 || screen.focusBlur > 0.15 || screen.zoomBlur > 0.15 ||
              screen.vignette > 0 else { return input }
        let center = CIVector(cgPoint: opticalPoint(screen.lensCenter ?? screen.focalPoint, screen: screen, extent: extent))
        let focus = screen.focalPoint.map { CIVector(x: $0.x, y: extent.maxY - $0.y) } ?? center
        let textured = ScreenOpticsRenderer.texture(screen.texture, input: input, extent: extent,
            center: screen.texture == .macro ? focus : center,
            amount: screen.textureAmount, time: time, magnification: screen.finalRect.width / max(1, extent.width),
            screen: screen)
        let image = blurredScreen(textured, screen: screen, center: center, extent: extent, pan: pan)
        let inverse = CIVector(x: 1 / max(extent.width, 1), y: 1 / max(extent.height, 1))
        return lensComposite?.apply(extent: textured.extent.intersection(extent), arguments: [
            textured, image, center, inverse, Float(min(max(screen.vignette, 0), 1))
        ]) ?? textured
    }

    private nonisolated static func opticalPoint(
        _ point: CompositionPoint?, screen: FrameScreenScene, extent: CGRect
    ) -> CGPoint {
        guard let point else { return CGPoint(x: extent.midX, y: extent.midY) }
        return ScreenOpticsRenderer.focus(CGPoint(x: point.x, y: extent.maxY - point.y), extent: extent, screen: screen)
    }

    private nonisolated static func blurredScreen(
        _ input: CIImage, screen: FrameScreenScene, center: CIVector, extent: CGRect, pan: CGFloat
    ) -> CIImage {
        var image = input
        if let exposure = screen.exposure {
            image = ScreenOpticsRenderer.motion(image, exposure: exposure, extent: extent)
        }
        let velocity = screen.motionBlur
        if pan > 0.35 {
            image = image.clampedToExtent().applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: pan, kCIInputAngleKey: atan2(-velocity.y, velocity.x)
            ]).cropped(to: extent)
        }
        if screen.focusBlur > 0.15 {
            image = fastGaussianBlur(image, radius: screen.focusBlur, extent: extent)
        }
        if screen.zoomBlur > 0.15 {
            image = image.clampedToExtent().applyingFilter("CIZoomBlur", parameters: [
                kCIInputCenterKey: center, kCIInputAmountKey: screen.zoomBlur
            ]).cropped(to: extent)
        }
        return image
    }

    nonisolated static func canvasDepth(_ image: CIImage, screen: FrameScreenScene, extent: CGRect) -> CIImage {
        guard screen.fieldBlur > 0.15 else { return image }
        let focus = opticalPoint(screen.focalPoint ?? screen.lensCenter, screen: screen, extent: extent)
        if let angle = screen.focusBandAngle {
            return diagonalDepth(image, center: focus, angle: angle, radius: screen.fieldBlur, extent: extent)
        }
        let unit = min(extent.width, extent.height)
        let mask = CIFilter.radialGradient()
        mask.center = focus
        mask.radius0 = Float(0.27 * unit)
        mask.radius1 = Float(0.72 * unit)
        mask.color0 = .black
        mask.color1 = .white
        guard let gradient = mask.outputImage?.cropped(to: extent) else { return image }
        let soft = fastGaussianBlur(image, radius: screen.fieldBlur, extent: extent)
        return soft.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: gradient
        ]).cropped(to: extent)
    }

    private nonisolated static func diagonalDepth(
        _ image: CIImage, center: CGPoint, angle: Double, radius: CGFloat, extent: CGRect
    ) -> CIImage {
        let unit = min(extent.width, extent.height)
        let nx = sin(angle) * unit
        let ny = cos(angle) * unit
        func point(_ distance: CGFloat) -> CGPoint {
            CGPoint(x: center.x + nx * distance, y: center.y + ny * distance)
        }
        func ramp(_ start: CGFloat, _ end: CGFloat) -> CIImage? {
            let gradient = CIFilter.smoothLinearGradient()
            gradient.point0 = point(start)
            gradient.point1 = point(end)
            gradient.color0 = .black
            gradient.color1 = .white
            return gradient.outputImage?.cropped(to: extent)
        }
        func layer(over base: CIImage, from start: CGFloat, to end: CGFloat, blur: CGFloat) -> CIImage {
            guard let upper = ramp(start, end), let lower = ramp(-start, -end) else { return base }
            let mask = upper.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: lower])
            let soft = image.clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: extent)
            return soft.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: mask
            ]).cropped(to: extent)
        }
        let middle = layer(over: image, from: 0.11, to: 0.30, blur: radius * 0.36)
        return layer(over: middle, from: 0.21, to: 0.52, blur: radius)
    }

    private nonisolated static func renderScreen(
        source: CIImage,
        scene: FrameScreenScene,
        canvasRect: CGRect,
        samplingBounds: CGRect
    ) -> CIImage? {
        let normalizedSource = SharedFrameOverlayRenderer.applyingMosaics(
            scene.mosaics,
            to: normalized(source)
        )
        let cropRect = sourceCropRect(
            sourceExtent: normalizedSource.extent,
            crop: scene.sourceCrop
        )
        guard cropRect.width > 1, cropRect.height > 1 else { return nil }
        let croppedSource = normalizedSource
            .cropped(to: cropRect)
            .transformed(
                by: CGAffineTransform(
                    translationX: -cropRect.minX,
                    y: -cropRect.minY
                )
            )

        let baseRect = coreImageRect(
            from: scene.baseRect,
            canvasHeight: canvasRect.height
        )
        let finalRect = coreImageRect(
            from: scene.finalRect,
            canvasHeight: canvasRect.height
        )
        guard baseRect.width > 0, baseRect.height > 0,
              finalRect.width > 0, finalRect.height > 0 else { return nil }

        let widthScale = baseRect.width / cropRect.width
        let heightScale = baseRect.height / cropRect.height
        let fitScale = scene.fillsFrame ? max(widthScale, heightScale) : min(widthScale, heightScale)
        let zoomScale = finalRect.width / baseRect.width
        let finalScale = fitScale * zoomScale
        guard finalScale.isFinite, finalScale > 0 else { return nil }
        let sourceToCanvas = CGAffineTransform(
            a: finalScale, b: 0, c: 0, d: finalScale,
            tx: finalRect.midX - cropRect.width / 2 * finalScale,
            ty: finalRect.midY - cropRect.height / 2 * finalScale
        )
        let sampleRect = CGRect(x: ceil(cropRect.minX), y: ceil(cropRect.minY),
                                width: floor(cropRect.maxX) - ceil(cropRect.minX),
                                height: floor(cropRect.maxY) - ceil(cropRect.minY))
        let transform = sourceToCanvas.translatedBy(x: -cropRect.minX, y: -cropRect.minY)
        let transformed = normalizedSource.clamped(to: sampleRect.isEmpty ? cropRect : sampleRect)
            .transformed(by: transform)
            .cropped(to: cropRect.applying(transform))

        let projectionRect = coreImageRect(
            from: scene.projectionRect,
            canvasHeight: canvasRect.height
        )
        let contentCornerRadius: Double = switch scene.decoration {
        case .none: scene.cornerRadius
        case let .chrome(chrome): chrome.contentCornerRadius
        }
        let projectionCornerRadius: Double = switch scene.decoration {
        case .none: scene.cornerRadius
        case let .chrome(chrome): chrome.outerCornerRadius
        }

        var cachedContentMask: CIImage?
        func contentMask() -> CIImage {
            if let cachedContentMask { return cachedContentMask }
            let mask = roundedMask(rect: finalRect, radius: contentCornerRadius)
            cachedContentMask = mask
            return mask
        }

        var cachedProjectionMask: CIImage?
        func projectionMask() -> CIImage {
            if let cachedProjectionMask { return cachedProjectionMask }
            let mask: CIImage = switch scene.decoration {
            case .none: contentMask()
            case let .chrome(chrome):
                roundedMask(rect: projectionRect, radius: chrome.outerCornerRadius)
            }
            cachedProjectionMask = mask
            return mask
        }

        var cachedChromeLayer: CIImage?
        func chromeLayer() -> CIImage? {
            if let cachedChromeLayer { return cachedChromeLayer }
            guard case let .chrome(chrome) = scene.decoration else { return nil }
            let layer = screenChromeLayer(
                chrome, canvasRect: canvasRect, renderExtent: projectionRect
            )
            cachedChromeLayer = layer
            return layer
        }

        func chromeForegroundLayer() -> CIImage? {
            guard case let .chrome(chrome) = scene.decoration else { return nil }
            return SharedFrameChromeRenderer.foreground(
                chrome, canvasRect: canvasRect, renderExtent: projectionRect
            )
        }

        var cachedBorderLayer: CIImage?
        func borderLayer() -> CIImage? {
            if let cachedBorderLayer { return cachedBorderLayer }
            guard scene.borderWidth > 0 else { return nil }
            let borderRect = projectionRect.insetBy(
                dx: -scene.borderWidth,
                dy: -scene.borderWidth
            )
            let borderMask = roundedMask(
                rect: borderRect,
                radius: projectionCornerRadius + scene.borderWidth
            )
            let border = coloredLayer(
                color: CIColor(scene.borderColor, alpha: scene.borderOpacity),
                mask: borderMask,
                canvasRect: borderRect
            )
            cachedBorderLayer = border
            return border
        }

        func decoratedLayer() -> CIImage {
            let mask = contentMask()
            let contentExtent = transformed.extent.intersection(mask.extent)
            var layer = transformed.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear)
                        .cropped(to: contentExtent),
                    kCIInputMaskImageKey: mask,
                ]
            ).cropped(to: contentExtent)
            if let chrome = chromeLayer() {
                let outerMask = projectionMask()
                let cardExtent = layer.extent.union(chrome.extent)
                    .intersection(outerMask.extent)
                var card = layer.composited(over: chrome)
                if let foreground = chromeForegroundLayer() {
                    card = foreground.composited(over: card)
                }
                layer = card.applyingFilter(
                    "CIBlendWithMask",
                    parameters: [
                        kCIInputBackgroundImageKey: CIImage(color: .clear)
                            .cropped(to: cardExtent),
                        kCIInputMaskImageKey: outerMask,
                    ]
                ).cropped(to: cardExtent)
            }
            if let border = borderLayer() { layer = layer.composited(over: border) }
            return layer
        }

        let identityProjection = isIdentityProjection(scene)
        let projectedLayer: CIImage
        if identityProjection {
            projectedLayer = decoratedLayer()
        } else {
            let projectionMapping = projectionMapping(
                projectedQuad: scene.projectedQuad,
                canvasHeight: canvasRect.height
            )
            let canvasToNative = sourceToCanvas.inverted()
            let nativeMask = roundedMask(
                rect: finalRect.applying(canvasToNative),
                radius: contentCornerRadius / finalScale
            )
            let nativeClippedSource = croppedSource.applyingFilter(
                "CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: croppedSource.extent),
                    kCIInputMaskImageKey: nativeMask,
                ]
            ).cropped(to: croppedSource.extent)
            if case .chrome = scene.decoration,
               let unifiedCard = unifiedDecoratedPerspectiveTransform(
                   nativeSource: nativeClippedSource,
                   canvasToNative: canvasToNative,
                   projectionRect: projectionRect,
                   chromeScene: scene.decoration,
                   projectionCornerRadius: projectionCornerRadius,
                   borderWidth: scene.borderWidth,
                   borderColor: scene.borderColor,
                   borderOpacity: scene.borderOpacity,
                   mapping: projectionMapping,
                   canvasRect: canvasRect
               ) {
                projectedLayer = unifiedCard
            } else if let directSource = directPerspectiveTransform(
                nativeClippedSource,
                canonicalDestinationRect: transformed.extent,
                projectionRect: projectionRect,
                mapping: projectionMapping
            ) {
                var projected = directSource
                if let chromeLayer = chromeLayer(),
                   let projectedChrome = perspectiveTransform(
                       chromeLayer,
                       sourceRect: projectionRect,
                       contentExtent: projectionRect,
                       mapping: projectionMapping
                ) {
                    projected = projected.composited(over: projectedChrome)
                    if let projectedMask = perspectiveTransform(
                        projectionMask(),
                        sourceRect: projectionRect,
                        contentExtent: projectionRect,
                        mapping: projectionMapping
                    ) {
                        projected = projected.applyingFilter(
                            "CIBlendWithMask",
                            parameters: [
                                kCIInputBackgroundImageKey: CIImage(color: .clear)
                                    .cropped(to: canvasRect),
                                kCIInputMaskImageKey: projectedMask,
                            ]
                        )
                    }
                    if let foreground = chromeForegroundLayer(),
                       let projectedForeground = perspectiveTransform(
                           foreground,
                           sourceRect: projectionRect,
                           contentExtent: projectionRect,
                           mapping: projectionMapping
                       ) {
                        projected = projectedForeground.composited(over: projected)
                    }
                }
                if let borderLayer = borderLayer(),
                   let projectedBorder = perspectiveTransform(
                       borderLayer,
                       sourceRect: projectionRect,
                       contentExtent: borderLayer.extent,
                       mapping: projectionMapping
                   ) {
                    projected = projected.composited(over: projectedBorder)
                }
                projectedLayer = projected
            } else {
                projectedLayer = decoratedLayer()
            }
        }

        var screenLayer = projectedLayer
        if let shadow = scene.shadow, shadow.opacity > 0 {
            let translatedShadow = blurredShadowMask(
                identityProjection ? projectionMask() : alphaMask(projectedLayer),
                radius: shadow.radius,
                offset: shadow.offset,
                scaledMask: identityProjection ? { scale in
                    roundedMask(rect: projectionRect.applying(CGAffineTransform(scaleX: scale, y: scale)),
                                radius: projectionCornerRadius * scale)
                } : nil
            )
            let shadowLayer = coloredLayer(
                color: CIColor(shadow.color, alpha: shadow.opacity),
                mask: translatedShadow,
                canvasRect: samplingBounds
            )
            screenLayer = projectedLayer.composited(over: shadowLayer)
        }
        let visibleExtent = screenLayer.extent.intersection(samplingBounds)
        guard !visibleExtent.isEmpty, !visibleExtent.isNull else {
            return CIImage(color: .clear).cropped(to: .zero)
        }
        return screenLayer.cropped(to: visibleExtent)
    }

    private nonisolated static func screenChromeLayer(
        _ chrome: FrameScreenChromeScene,
        canvasRect: CGRect,
        renderExtent: CGRect,
        coordinateTransform: CGAffineTransform = .identity
    ) -> CIImage {
        SharedFrameChromeRenderer.background(
            chrome,
            canvasRect: canvasRect,
            renderExtent: renderExtent,
            coordinateTransform: coordinateTransform
        )
    }

    private nonisolated static func renderCamera(
        source: CIImage,
        scene: FrameCameraScene,
        tracking: CameraBeautyFrame?,
        over background: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        let contentRect = coreImageRect(
            from: scene.rect,
            canvasHeight: canvasRect.height
        )
        let bleed = scene.usesCircularCorners ? 3 * max(1, min(canvasRect.width, canvasRect.height) / 1080) : 0
        let underlayRect = contentRect.insetBy(dx: -bleed, dy: -bleed)
        let underlayRadius = scene.cornerRadius + bleed
        let transparent = CIImage(color: .clear).cropped(to: underlayRect)
        func mask(_ rect: CGRect, radius: CGFloat) -> CIImage {
            if scene.usesCircularCorners && radius > 0 {
                let generator = CIFilter.roundedRectangleGenerator()
                generator.extent = rect
                generator.radius = Float(min(radius, min(rect.width, rect.height) / 2))
                generator.color = .white
                if let image = generator.outputImage { return image.cropped(to: rect) }
            }
            return roundedMask(rect: rect, radius: radius)
        }
        let cameraMask = mask(underlayRect, radius: underlayRadius)
        let borderOuterRect = underlayRect.insetBy(
            dx: -scene.borderWidth,
            dy: -scene.borderWidth
        )
        let borderOuterMask = scene.borderWidth > 0
            ? mask(
                borderOuterRect,
                radius: underlayRadius + scene.borderWidth
            )
            : cameraMask
        var cameraLayer = transparent

        if let shadow = scene.shadow, shadow.opacity > 0 {
            let shadowMask = blurredShadowMask(borderOuterMask, radius: shadow.radius, offset: shadow.offset) { scale in
                mask(borderOuterRect.applying(CGAffineTransform(scaleX: scale, y: scale)),
                     radius: (underlayRadius + scene.borderWidth) * scale)
            }
            cameraLayer = coloredLayer(
                color: CIColor(shadow.color, alpha: shadow.opacity),
                mask: shadowMask,
                canvasRect: canvasRect
            ).composited(over: cameraLayer)
        }

        if scene.borderWidth > 0 {
            let border = coloredLayer(
                color: CIColor(scene.borderColor),
                mask: ringMask(
                    outer: borderOuterMask,
                    inner: cameraMask,
                    canvasRect: borderOuterRect
                ),
                canvasRect: canvasRect
            )
            cameraLayer = border.composited(over: cameraLayer)
        }

        let retouched = CameraBeautyRenderer.apply(to: source, settings: scene.beauty, tracking: tracking)
        let normalizedSource = normalized(retouched)
        guard let fill = scene.contentFill ?? CameraContentFill.layout(
            sourceWidth: normalizedSource.extent.width,
            sourceHeight: normalizedSource.extent.height,
            target: scene.rect, focus: scene.sourceFocus, contentScale: scene.contentScale
        ) else { return background }
        guard let sourceCrop = cameraSourceCropRect(
            sourceExtent: normalizedSource.extent,
            layout: fill
        ) else { return background }
        let scaleX = contentRect.width / sourceCrop.width
        let scaleY = contentRect.height / sourceCrop.height
        var placed = normalizedSource
            .clampedToExtent()
            .transformed(by: CGAffineTransform(
                translationX: -sourceCrop.minX,
                y: -sourceCrop.minY
            ))
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(
                translationX: contentRect.minX,
                y: contentRect.minY
            ))
        if scene.isMirrored {
            let axis = CGFloat(fill.mirrorAxisX)
            placed = placed
                .transformed(by: CGAffineTransform(translationX: -axis, y: 0))
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: axis, y: 0))
        }
        let clipped = placed.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: transparent,
                kCIInputMaskImageKey: cameraMask,
            ]
        ).cropped(to: underlayRect)
        cameraLayer = clipped.composited(over: cameraLayer)
        let visibleLayer = scene.opacity >= 0.999
            ? cameraLayer
            : cameraLayer.applyingFilter(
                "CIColorMatrix",
                parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: scene.opacity),
                ]
            )
        return visibleLayer.composited(over: background).cropped(to: canvasRect)
    }

    nonisolated static func cameraSourceCropRect(
        sourceExtent: CGRect,
        layout: CameraContentFillLayout
    ) -> CGRect? {
        let declared = layout.source
        let visible = layout.visibleSource
        guard sourceExtent.width.isFinite,
              sourceExtent.height.isFinite,
              sourceExtent.width > 0,
              sourceExtent.height > 0,
              declared.width.isFinite,
              declared.height.isFinite,
              declared.width > 0,
              declared.height > 0 else { return nil }
        let x = (visible.x - declared.x) / declared.width
        let y = (visible.y - declared.y) / declared.height
        let width = visible.width / declared.width
        let height = visible.height / declared.height
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0 else { return nil }
        let crop = CGRect(
            x: sourceExtent.minX + sourceExtent.width * x,
            y: sourceExtent.minY + sourceExtent.height * (1 - y - height),
            width: sourceExtent.width * width,
            height: sourceExtent.height * height
        ).intersection(sourceExtent)
        guard !crop.isNull, crop.width > 0, crop.height > 0 else { return nil }
        return crop
    }

    nonisolated static func isIdentityProjection(
        _ scene: FrameScreenScene,
        tolerance: Double = 0.35
    ) -> Bool {
        let rect = scene.projectionRect
        guard rect.width > 0, rect.height > 0 else { return true }
        let expected = ProjectedScreenQuad(
            topLeft: CompositionPoint(x: rect.x, y: rect.y),
            topRight: CompositionPoint(x: rect.x + rect.width, y: rect.y),
            bottomRight: CompositionPoint(
                x: rect.x + rect.width,
                y: rect.y + rect.height
            ),
            bottomLeft: CompositionPoint(x: rect.x, y: rect.y + rect.height)
        )
        let actual = scene.projectedQuad
        let values = [
            actual.topLeft.x, actual.topLeft.y,
            actual.topRight.x, actual.topRight.y,
            actual.bottomRight.x, actual.bottomRight.y,
            actual.bottomLeft.x, actual.bottomLeft.y,
        ]
        guard values.allSatisfy(\.isFinite) else { return true }
        return approximatelyEqual(actual.topLeft, expected.topLeft, tolerance: tolerance)
            && approximatelyEqual(actual.topRight, expected.topRight, tolerance: tolerance)
            && approximatelyEqual(
                actual.bottomRight,
                expected.bottomRight,
                tolerance: tolerance
            )
            && approximatelyEqual(
                actual.bottomLeft,
                expected.bottomLeft,
                tolerance: tolerance
            )
    }

    private nonisolated static func approximatelyEqual(
        _ lhs: CompositionPoint,
        _ rhs: CompositionPoint,
        tolerance: Double
    ) -> Bool {
        abs(lhs.x - rhs.x) <= tolerance && abs(lhs.y - rhs.y) <= tolerance
    }

    private nonisolated static func perspectiveTransform(
        _ image: CIImage,
        sourceRect: CGRect,
        contentExtent: CGRect,
        mapping: UnitSquareHomography?
    ) -> CIImage? {
        guard sourceRect.width > 0, sourceRect.height > 0,
              contentExtent.width > 0, contentExtent.height > 0,
              let mapping,
              let contentDestination = projectedDestinationQuad(
                  for: contentExtent,
                  relativeTo: sourceRect,
                  mapping: mapping
              ) else { return nil }

        return perspectiveTransform(
            image.cropped(to: contentExtent),
            inputExtent: contentExtent,
            destination: contentDestination
        )
    }

    private nonisolated static func directPerspectiveTransform(
        _ image: CIImage,
        canonicalDestinationRect: CGRect,
        projectionRect: CGRect,
        mapping: UnitSquareHomography?
    ) -> CIImage? {
        guard image.extent.width > 0, image.extent.height > 0,
              projectionRect.width > 0, projectionRect.height > 0,
              canonicalDestinationRect.width > 0,
              canonicalDestinationRect.height > 0 else { return nil }
        guard let mapping,
              let contentDestination = projectedDestinationQuad(
                  for: canonicalDestinationRect,
                  relativeTo: projectionRect,
                  mapping: mapping
              ) else { return nil }
        return perspectiveTransform(
            image,
            inputExtent: image.extent,
            destination: contentDestination
        )
    }

    private nonisolated static func unifiedDecoratedPerspectiveTransform(
        nativeSource: CIImage,
        canvasToNative: CGAffineTransform,
        projectionRect: CGRect,
        chromeScene decoration: FrameScreenDecoration,
        projectionCornerRadius: Double,
        borderWidth: Double,
        borderColor: HexColor,
        borderOpacity: Double,
        mapping: UnitSquareHomography?,
        canvasRect: CGRect
    ) -> CIImage? {
        guard let mapping else { return nil }
        let nativeProjectionRect = projectionRect
            .applying(canvasToNative)
            .standardized
        guard nativeProjectionRect.width > 0,
              nativeProjectionRect.height > 0 else { return nil }

        guard case let .chrome(chrome) = decoration else { return nil }
        let nativeChrome = screenChromeLayer(
            chrome,
            canvasRect: canvasRect,
            renderExtent: nativeProjectionRect,
            coordinateTransform: canvasToNative
        )
        let nativeScaleX = hypot(canvasToNative.a, canvasToNative.b)
        let nativeScaleY = hypot(canvasToNative.c, canvasToNative.d)
        let nativeRadiusScale = max(min(nativeScaleX, nativeScaleY), 0.000_1)
        let nativeMask = roundedMask(
            rect: nativeProjectionRect,
            radius: projectionCornerRadius * nativeRadiusScale
        )
        let nativeTransparent = CIImage(color: .clear)
            .cropped(to: nativeProjectionRect)
        var nativeCard = nativeSource.composited(over: nativeChrome)
        if let nativeForeground = SharedFrameChromeRenderer.foreground(
            chrome,
            canvasRect: canvasRect,
            renderExtent: nativeProjectionRect,
            coordinateTransform: canvasToNative
        ) {
            nativeCard = nativeForeground.composited(over: nativeCard)
        }
        var card = nativeCard
            .applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: nativeTransparent,
                    kCIInputMaskImageKey: nativeMask,
                ]
            )
            .cropped(to: nativeProjectionRect)
        var footprint = nativeProjectionRect

        let nativeBorderWidth = borderWidth * nativeRadiusScale
        if nativeBorderWidth > 0 {
            let nativeBorderRect = nativeProjectionRect.insetBy(
                dx: -nativeBorderWidth,
                dy: -nativeBorderWidth
            )
            let nativeBorderMask = roundedMask(
                rect: nativeBorderRect,
                radius: projectionCornerRadius * nativeRadiusScale
                    + nativeBorderWidth
            )
            let nativeBorder = coloredLayer(
                color: CIColor(borderColor, alpha: borderOpacity),
                mask: nativeBorderMask,
                canvasRect: nativeBorderRect
            )
            card = card.composited(over: nativeBorder)
            footprint = footprint.union(nativeBorderRect)
        }

        guard footprint.width > 0, footprint.height > 0 else { return nil }
        return perspectiveTransform(
            card,
            sourceRect: nativeProjectionRect,
            contentExtent: footprint,
            mapping: mapping
        )
    }

    private nonisolated static func projectionMapping(
        projectedQuad: ProjectedScreenQuad,
        canvasHeight: CGFloat
    ) -> UnitSquareHomography? {
        UnitSquareHomography(destination: CoreImageQuad(
            topLeft: coreImagePoint(projectedQuad.topLeft, canvasHeight: canvasHeight),
            topRight: coreImagePoint(projectedQuad.topRight, canvasHeight: canvasHeight),
            bottomRight: coreImagePoint(
                projectedQuad.bottomRight,
                canvasHeight: canvasHeight
            ),
            bottomLeft: coreImagePoint(
                projectedQuad.bottomLeft,
                canvasHeight: canvasHeight
            )
        ))
    }

    private nonisolated static func projectedDestinationQuad(
        for contentRect: CGRect,
        relativeTo sourceRect: CGRect,
        mapping: UnitSquareHomography
    ) -> CoreImageQuad? {
        func projectedPoint(x: CGFloat, y: CGFloat) -> CGPoint? {
            mapping.map(
                x: (x - sourceRect.minX) / sourceRect.width,
                y: (y - sourceRect.minY) / sourceRect.height
            )
        }

        guard let topLeft = projectedPoint(
            x: contentRect.minX,
            y: contentRect.maxY
        ), let topRight = projectedPoint(
            x: contentRect.maxX,
            y: contentRect.maxY
        ), let bottomRight = projectedPoint(
            x: contentRect.maxX,
            y: contentRect.minY
        ), let bottomLeft = projectedPoint(
            x: contentRect.minX,
            y: contentRect.minY
        ) else { return nil }

        return CoreImageQuad(
            topLeft: topLeft,
            topRight: topRight,
            bottomRight: bottomRight,
            bottomLeft: bottomLeft
        )
    }

    private nonisolated static func perspectiveTransform(
        _ image: CIImage,
        inputExtent: CGRect,
        destination: CoreImageQuad
    ) -> CIImage? {
        return image
            .cropped(to: inputExtent)
            .applyingFilter(
                "CIPerspectiveTransformWithExtent",
                parameters: [
                    "inputExtent": CIVector(cgRect: inputExtent),
                    "inputTopLeft": CIVector(cgPoint: destination.topLeft),
                    "inputTopRight": CIVector(cgPoint: destination.topRight),
                    "inputBottomRight": CIVector(cgPoint: destination.bottomRight),
                    "inputBottomLeft": CIVector(cgPoint: destination.bottomLeft),
                ]
            )
    }

    private nonisolated static func coreImagePoint(
        _ point: CompositionPoint,
        canvasHeight: CGFloat
    ) -> CGPoint {
        CGPoint(x: point.x, y: Double(canvasHeight) - point.y)
    }

    private nonisolated static func alphaMask(_ image: CIImage) -> CIImage {
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
        return image.applyingFilter(
            "CIColorMatrix",
            parameters: [
                "inputRVector": alpha,
                "inputGVector": alpha,
                "inputBVector": alpha,
                "inputAVector": alpha,
            ]
        )
    }

    private struct CoreImageQuad {
        var topLeft: CGPoint
        var topRight: CGPoint
        var bottomRight: CGPoint
        var bottomLeft: CGPoint
    }

    private struct UnitSquareHomography {
        private let a, b, c: Double
        private let d, e, f: Double
        private let g, h: Double

        init?(destination: CoreImageQuad) {
            let x0 = Double(destination.bottomLeft.x), y0 = Double(destination.bottomLeft.y)
            let x1 = Double(destination.bottomRight.x), y1 = Double(destination.bottomRight.y)
            let x2 = Double(destination.topRight.x), y2 = Double(destination.topRight.y)
            let x3 = Double(destination.topLeft.x), y3 = Double(destination.topLeft.y)
            guard x0.isFinite, y0.isFinite, x1.isFinite, y1.isFinite,
                  x2.isFinite, y2.isFinite, x3.isFinite, y3.isFinite else {
                return nil
            }
            let dx1 = x1 - x2, dx2 = x3 - x2, sx = x0 - x1 + x2 - x3
            let dy1 = y1 - y2, dy2 = y3 - y2, sy = y0 - y1 + y2 - y3
            let det = dx1 * dy2 - dx2 * dy1
            guard det.isFinite, abs(det) > 1e-12 else { return nil }
            let g = (sx * dy2 - sy * dx2) / det
            let h = (dx1 * sy - dy1 * sx) / det
            let a = x1 - x0 + g * x1
            let b = x3 - x0 + h * x3
            let d = y1 - y0 + g * y1
            let e = y3 - y0 + h * y3
            guard a.isFinite, b.isFinite, d.isFinite, e.isFinite, g.isFinite, h.isFinite else {
                return nil
            }
            self.a = a; self.b = b; self.c = x0
            self.d = d; self.e = e; self.f = y0
            self.g = g; self.h = h
        }

        func map(x: CGFloat, y: CGFloat) -> CGPoint? {
            let x = Double(x)
            let y = Double(y)
            let denominator = g * x + h * y + 1
            guard denominator.isFinite, abs(denominator) > 0.000_000_001 else {
                return nil
            }
            let projectedX = (a * x + b * y + c) / denominator
            let projectedY = (d * x + e * y + f) / denominator
            guard projectedX.isFinite, projectedY.isFinite else { return nil }
            return CGPoint(x: projectedX, y: projectedY)
        }
    }

    nonisolated static func blurredShadowMask(
        _ mask: CIImage,
        radius: CGFloat,
        offset: CompositionPoint,
        scaledMask: ((CGFloat) -> CIImage)? = nil
    ) -> CIImage {
        let translated = mask.transformed(
            by: CGAffineTransform(
                translationX: offset.x,
                y: -offset.y
            )
        )
        guard radius > 0.01 else { return translated }
        let minEdge = min(translated.extent.width, translated.extent.height)
        let scale: CGFloat
        if radius > 10, minEdge >= 32 {
            scale = max(0.25, min(0.5, 8.0 / radius))
        } else {
            scale = 1.0
        }
        guard scale < 0.99 else {
            return translated.applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: radius]
            )
        }
        let low: CIImage
        if let scaledMask {
            low = scaledMask(scale).transformed(by: CGAffineTransform(
                translationX: offset.x * scale, y: -offset.y * scale))
        } else {
            low = translated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        return low
            .applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: radius * scale]
            )
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    nonisolated static func fastGaussianBlur(
        _ image: CIImage,
        radius: CGFloat,
        extent: CGRect
    ) -> CIImage {
        let minEdge = min(extent.width, extent.height)
        guard radius > 8, minEdge >= 64 else {
            return image
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: extent)
        }
        let scale = max(0.25, min(0.5, 8.0 / radius))
        return image
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * scale])
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .cropped(to: extent)
    }

    nonisolated static func normalized(_ image: CIImage) -> CIImage {
        image.transformed(
            by: CGAffineTransform(
                translationX: -image.extent.minX,
                y: -image.extent.minY
            )
        )
    }

    nonisolated static func roundedMask(
        rect: CGRect,
        radius: CGFloat
    ) -> CIImage {
        ContinuousCornerMask.mask(rect: rect, radius: radius)
    }

    nonisolated static func coloredLayer(
        color: CIColor,
        mask: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        let extent = canvasRect.intersection(mask.extent)
        guard !extent.isEmpty, !extent.isNull else {
            return CIImage(color: .clear).cropped(to: .zero)
        }
        let foreground = CIImage(color: color).cropped(to: extent)
        let transparent = CIImage(color: .clear).cropped(to: extent)
        return foreground.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: transparent,
                kCIInputMaskImageKey: mask,
            ]
        ).cropped(to: extent)
    }

    nonisolated static func ringMask(
        outer: CIImage,
        inner: CIImage,
        canvasRect: CGRect
    ) -> CIImage {
        let extent = canvasRect.intersection(outer.extent)
        guard !extent.isEmpty, !extent.isNull else {
            return CIImage(color: .clear).cropped(to: .zero)
        }
        return outer.applyingFilter(
            "CISourceOutCompositing",
            parameters: [kCIInputBackgroundImageKey: inner]
        )
        .cropped(to: extent)
    }
}

extension CIColor {
    convenience init(_ color: HexColor, alpha: CGFloat = 1) {
        let components = color.components
        self.init(
            red: CGFloat(components.red),
            green: CGFloat(components.green),
            blue: CGFloat(components.blue),
            alpha: alpha
        )
    }
}
