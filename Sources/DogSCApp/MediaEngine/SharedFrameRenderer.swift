import AppKit
import CoreImage
import CoreText
import CoreImage.CIFilterBuiltins
import Foundation
import RecorderCore
import SwiftUI

/// API-specific media frames consumed by the shared Core Image compositor.
/// Project state and timeline interpretation deliberately do not cross this
/// boundary; all geometry and visual values live in the immutable `FrameScene`.
struct SharedFrameRenderResources: @unchecked Sendable {
    var screen: CIImage
    var camera: CIImage?
    var cameraBeauty: CameraBeautyFrame?
    var wallpaper: CIImage?
    var cursor: CIImage?
    var stickers: [String: CIImage]
    /// Rive frames already rendered for this exact output time, by clip id.
    var animations: [UUID: CIImage]
    /// Overlay video frames for this output time, by clip id.
    var videos: [UUID: CIImage] = [:]
    /// EDT-071: the live-drawn HTML motion of a main-track clip. It takes the
    /// place of the screen source (whose frame there is only a stand-in).
    var insertedMotion: CIImage?
    var insertedImage: CIImage?
    var timedStickers: [UUID: CIImage] = [:]
    /// A caller-owned, already-lowered canvas background. The editor keeps
    /// this immutable CIImage alive across playback frames so Core Image can
    /// retain one GPU intermediate instead of uploading and blurring the same
    /// wallpaper again for every decoded video frame. Export leaves it nil and
    /// therefore keeps its existing frame-local lowering contract.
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

/// The single Core Image lowering of a backend-neutral `FrameScene`.
///
/// A screen-attached cursor is composited into the decorated screen layer
/// before that layer is projected. Preview and export therefore share one
/// perspective implementation, while the camera remains an independent top
/// layer. An axis-aligned quad takes the original 2D path byte-for-byte.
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
        let projectsScreen = !isIdentityProjection(scene.screen)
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
            // Over black, like the stand-in it replaces; until the first page
            // frame lands the span simply stays black.
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: resources.screen.extent)
            if let motion = resources.insertedMotion, motion.extent.width > 0, motion.extent.height > 0 {
                // Drawn at the output size; the screen layer fits it into the
                // frame (cover), so no second scale happens here.
                let placed = motion.transformed(by: CGAffineTransform(translationX: -motion.extent.minX, y: -motion.extent.minY))
                resources.screen = placed.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0))).cropped(to: placed.extent)
            } else {
                resources.screen = black
            }
        }
        // Insert an attached camera next to its owner in the mixed visual stack.
        // A higher title or video can still cover it, and a lower video cannot
        // fill the aperture between a template and its camera.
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
            // Only stickers that opt in contribute camera blur.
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
                guard let renderedScreen = renderScreen(
                    source: resources.screen,
                    scene: scene.screen,
                    attachedCursorScene: projectsScreen && hasAttachedCursor
                        ? scene.cursor
                        : nil,
                    attachedCursorSource: projectsScreen && hasAttachedCursor
                        ? resources.cursor
                        : nil,
                    over: transparent,
                    canvasRect: canvasRect
                ) else { return result }
                result = applyingOpacity(
                    renderedScreen,
                    screenVisibility
                ).composited(over: result).cropped(to: canvasRect)
            case .cursor:
                // A projected screen owns its cursor so both are lowered by
                // the same homography. The identity fast path deliberately
                // retains the former separate cursor composition.
                if projectsScreen && hasAttachedCursor { continue }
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
                result = applyingFocusEffect(
                    scene.screen.focusEffect, source: resources.screen,
                    screen: scene.screen, to: result, canvasRect: canvasRect
                )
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
                // EDT-054: pictures, motion graphics and videos share one layer
                // order (`layerIndex`, then video < sticker < animation), so a
                // later role must not draw them again.
                guard !drewOverlayLayers else { continue }
                drewOverlayLayers = true
                if !scene.stickers.isEmpty {
                    // "Hide screen" means the authored canvas background is the
                    // backdrop; ease any requested screen blur with its phase.
                    let baseBlur = scene.stickerBackdrop.screenBlur
                        * (1 - min(max(screenSuppression, 0), 1))
                    if baseBlur > 0.01 {
                        result = Self.fastGaussianBlur(result, radius: baseBlur, extent: canvasRect)
                    }
                }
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
                        guard let source = resources.timedStickers[sticker.id] ?? resources.stickers[sticker.relativePath] else { continue }
                        result = SharedFrameOverlayRenderer.renderSticker(
                            source: source, scene: sticker, over: result, canvasRect: canvasRect)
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
                        var placed = source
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
                        result = applyingOpacity(placed, video.opacity).composited(over: result).cropped(to: canvasRect)
                    case let .animation(animation):
                        guard let source = resources.animations[animation.id],
                              source.extent.width > 0, source.extent.height > 0 else { continue }
                        let targetWidth = canvasRect.width * CGFloat(animation.width)
                        let scale = targetWidth / source.extent.width
                        let size = CGSize(width: targetWidth, height: source.extent.height * scale)
                        let center = CGPoint(x: canvasRect.minX + canvasRect.width * CGFloat(animation.position.x),
                                             y: canvasRect.maxY - canvasRect.height * CGFloat(animation.position.y))
                        let placed = source
                            .transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
                            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                            .transformed(by: CGAffineTransform(translationX: center.x - size.width / 2, y: center.y - size.height / 2))
                        var graphic = applyingOpacity(placed, animation.opacity)
                        if let matte = animation.movingMatte, let camera = scene.camera, resources.camera != nil {
                            graphic = movingMatte(graphic, matte: matte, canvas: canvasRect,
                                                  cameraOpacity: camera.opacity * cameraVisibility)
                        }
                        result = graphic.composited(over: result).cropped(to: canvasRect)
                    }
                }
            case .subtitles:
                if let subtitle = scene.subtitle,
                   let image = SubtitleRasterizer.image(for: subtitle, canvasRect: canvasRect) {
                    result = image.composited(over: result).cropped(to: canvasRect)
                }
            }
        }
        return result.cropped(to: canvasRect)
    }

    /// Keep a flattened foreground (including its hole and lettering) registered
    /// to the moving aperture. Painting camera pixels back over a stationary
    /// hole leaves both silhouettes visible throughout the 240 ms handoff.
    private nonisolated static func movingMatte(
        _ graphic: CIImage, matte: FrameAnimationScene.MovingMatte, canvas: CGRect, cameraOpacity: Double
    ) -> CIImage {
        let source = coreImageRect(from: matte.aperture, canvasHeight: canvas.height)
        let target = coreImageRect(from: matte.presented, canvasHeight: canvas.height)
        guard !source.isEmpty, !target.isEmpty else { return graphic }
        let transform = CGAffineTransform(translationX: target.minX, y: target.minY)
            .scaledBy(x: target.width / source.width, y: target.height / source.height)
            .translatedBy(x: -source.minX, y: -source.minY)
        // Extend the authored outer pixels up to the original plate bounds
        // when the moving plate shrinks. Transparent edges stay transparent.
        let moved = graphic.clampedToExtent().transformed(by: transform).cropped(to: graphic.extent)
        let mask = CIFilter.roundedRectangleGenerator()
        mask.extent = target
        mask.radius = Float(min(matte.cornerRadius, min(target.width, target.height) / 2))
        mask.color = CIColor(red: 1, green: 1, blue: 1, alpha: matte.reveal * cameraOpacity)
        guard let aperture = mask.outputImage else { return moved }
        return moved.applyingFilter("CISourceOutCompositing",
                                    parameters: [kCIInputBackgroundImageKey: aperture.cropped(to: target)])
    }

    private nonisolated static func applyingOpacity(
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

    /// Spotlight is a single dimming layer over the complete base composite.
    /// At this point the wallpaper, recorded pixels, screen chrome, border,
    /// shadow and cursor already form one image; camera, stickers and progress
    /// have not yet been drawn. The authored source rectangle stays untouched
    /// while everything outside it is darkened through the same crop, zoom and
    /// perspective geometry as the recorded screen.
    private nonisolated static func applyingFocusEffect(
        _ focus: FrameFocusScene?, source: CIImage, screen: FrameScreenScene,
        to base: CIImage, canvasRect: CGRect
    ) -> CIImage {
        guard let focus, focus.progress > 0.001 else { return base }
        let sourceExtent = normalized(source).extent
        let crop = sourceCropRect(sourceExtent: sourceExtent, crop: screen.sourceCrop)
        let finalRect = coreImageRect(from: screen.finalRect, canvasHeight: canvasRect.height)
        let baseRect = coreImageRect(from: screen.baseRect, canvasHeight: canvasRect.height)
        guard crop.width > 1, crop.height > 1, baseRect.width > 0 else { return base }
        // Clamp focus into the active crop so pointer/focus motion near a
        // cropped border smoothly rests at the edge instead of blinking off.
        let rawSourcePoint = CGPoint(
            x: focus.center.x * sourceExtent.width,
            y: (1 - focus.center.y) * sourceExtent.height
        )
        let sourcePoint = CGPoint(
            x: min(max(rawSourcePoint.x, crop.minX), crop.maxX),
            y: min(max(rawSourcePoint.y, crop.minY), crop.maxY)
        )
        let scale = min(baseRect.width / crop.width, baseRect.height / crop.height)
            * finalRect.width / baseRect.width
        let placed = CGRect(x: finalRect.midX - crop.width * scale / 2,
                            y: finalRect.midY - crop.height * scale / 2,
                            width: crop.width * scale, height: crop.height * scale)
        let point = CGPoint(x: placed.minX + (sourcePoint.x - crop.minX) * scale,
                            y: placed.minY + (sourcePoint.y - crop.minY) * scale)
        let shortEdge = min(placed.width, placed.height)
        let radius = focus.effect.clearHalfWidth(shortEdge: shortEdge)
        let projectionRect = coreImageRect(from: screen.projectionRect, canvasHeight: canvasRect.height)

        // Build continuous optical depth map: 0.0 (black) = razor-sharp focal
        // plane, smoothly ramping to 1.0 (white) = full out-of-focus bokeh.
        let depthMaskInSource: CIImage?
        if focus.effect.resolvedShape == .linear {
            let angle = focus.resolvedAngleDegrees * .pi / 180
            // Angle follows the source image's top-left coordinates.
            let normal = CGPoint(x: -sin(angle), y: -cos(angle))
            let feather = focus.effect.featherWidth(shortEdge: shortEdge)
            func halfPlane(_ sign: CGFloat) -> CIImage? {
                let filterName = CIFilter(name: "CISmoothLinearGradient") != nil
                    ? "CISmoothLinearGradient" : "CILinearGradient"
                return CIFilter(name: filterName, parameters: [
                    "inputPoint0": CIVector(x: point.x + normal.x * radius * sign,
                                            y: point.y + normal.y * radius * sign),
                    "inputPoint1": CIVector(x: point.x + normal.x * (radius + feather) * sign,
                                            y: point.y + normal.y * (radius + feather) * sign),
                    "inputColor0": CIColor.black, "inputColor1": CIColor.white,
                ])?.outputImage
            }
            if let positive = halfPlane(1), let negative = halfPlane(-1) {
                depthMaskInSource = positive.applyingFilter("CIMaximumCompositing",
                    parameters: [kCIInputBackgroundImageKey: negative])
            } else { depthMaskInSource = nil }
        } else {
            let feather = max(radius * focus.effect.softness * 1.6, 1)
            depthMaskInSource = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(cgPoint: point),
                "inputRadius0": radius,
                "inputRadius1": radius + feather,
                "inputColor0": CIColor.black, "inputColor1": CIColor.white,
            ])?.outputImage
        }
        guard let depthMaskInSource else { return base }
        let blurMask: CIImage
        if isIdentityProjection(screen) {
            blurMask = depthMaskInSource.cropped(to: canvasRect)
        } else {
            let mapping = projectionMapping(projectedQuad: screen.projectedQuad,
                                            canvasHeight: canvasRect.height)
            guard let projected = perspectiveTransform(
                depthMaskInSource.cropped(to: projectionRect), sourceRect: projectionRect,
                contentExtent: projectionRect, mapping: mapping
            ) else { return base }
            blurMask = projected.composited(over: CIImage(color: .white).cropped(to: canvasRect))
        }

        let amount = focus.progress
        let maxBlurRadius = focus.effect.blur * 32 * min(canvasRect.width, canvasRect.height) / 1080 * amount
        var result = base
        if maxBlurRadius > 0.05 {
            // True continuous variable-radius optical depth of field: focal
            // plane pixels sample at 0 px (native sharpness) and defocus grows
            // progressively with distance — eliminating double-image ghosting.
            if let variableBlur = CIFilter(name: "CIMaskedVariableBlur", parameters: [
                kCIInputImageKey: base.clampedToExtent(),
                "inputMask": blurMask,
                kCIInputRadiusKey: maxBlurRadius,
            ])?.outputImage {
                result = variableBlur.cropped(to: canvasRect)
            } else {
                let blurScale = min(1, 1600 / max(canvasRect.width, canvasRect.height))
                let working = base.transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
                let outside = working.clampedToExtent().applyingFilter("CIGaussianBlur",
                    parameters: [kCIInputRadiusKey: maxBlurRadius * blurScale])
                    .transformed(by: CGAffineTransform(scaleX: 1 / blurScale, y: 1 / blurScale))
                    .cropped(to: canvasRect)
                result = outside.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: base,
                    kCIInputMaskImageKey: blurMask,
                ]).cropped(to: canvasRect)
            }
        }
        if focus.effect.dimming > 0 {
            let dimAlpha = min(max(focus.effect.dimming * amount, 0), 1)
            let darkened = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: dimAlpha))
                .cropped(to: canvasRect).composited(over: result)
            result = darkened.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: result,
                kCIInputMaskImageKey: blurMask,
            ]).cropped(to: canvasRect)
        }
        return result.cropped(to: canvasRect)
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
        var focusMask = CIImage(color: .clear).cropped(to: canvasRect)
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
            // The focus itself is always the untouched base image. Transition
            // timing only fades the outside dimming opacity; it must never
            // darken or soften the area the user explicitly selected.
            focusMask = outputMask
                .composited(over: focusMask)
                .cropped(to: canvasRect)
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
                kCIInputMaskImageKey: focusMask,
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

    private nonisolated static func renderScreen(
        source: CIImage,
        scene: FrameScreenScene,
        attachedCursorScene: FrameCursorScene?,
        attachedCursorSource: CIImage?,
        over background: CIImage,
        canvasRect: CGRect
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
        // Reconstruct the former viewport transform from the canonical base and
        // final rectangles. This retains the exact 2D lowering while keeping
        // viewport-specific project state out of the renderer boundary.
        let zoomScale = finalRect.width / baseRect.width
        // EXP-001 / PRE-006: map the original cropped source straight into the
        // final zoomed rectangle. The former path first fitted and masked at
        // `baseRect`, then enlarged that intermediate image; small text was
        // therefore downsampled before a 1.6x/2x zoom. One combined transform
        // retains every source pixel until the final output sampling pass.
        let finalScale = fitScale * zoomScale
        guard finalScale.isFinite, finalScale > 0 else { return nil }
        let sourceToCanvas = CGAffineTransform(
            a: finalScale, b: 0, c: 0, d: finalScale,
            tx: finalRect.midX - cropRect.width / 2 * finalScale,
            ty: finalRect.midY - cropRect.height / 2 * finalScale
        )
        // Sample opaque edge pixels before clipping in output space. Cropping a
        // fractional source row first otherwise magnifies its transparent fringe.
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

        // The native 3D path below owns its own card/masks. Do not eagerly
        // rasterize zoomed output-space masks and chrome just to discard them.
        // These frame-local helpers preserve the exact 2D/fallback geometry,
        // but allocate only the surfaces actually consumed by that path.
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

        let attachedCursor: SharedFrameCursorLayer? = if let cursorScene = attachedCursorScene,
                                             let cursorSource = attachedCursorSource {
            SharedFrameCursorRenderer.layer(
                source: cursorSource,
                scene: cursorScene,
                canvasRect: canvasRect
            )
        } else {
            nil
        }
        func decoratedLayer() -> CIImage {
            let mask = contentMask()
            // Transparent canvas-sized backings made a moving 2D card carry
            // the complete output raster into every later blend and shadow.
            // Keep the same output-space mask and source sampling, but discard
            // only pixels that are already clear outside their intersection.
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
            // Preserve the existing outside border behind the clipped card.
            if let border = borderLayer() { layer = layer.composited(over: border) }
            if let cursor = attachedCursor { layer = cursor.image.composited(over: layer) }
            return layer
        }

        let identityProjection = isIdentityProjection(scene)
        let projectedLayer: CIImage
        if identityProjection {
            // Do not send ordinary 2D frames through a perspective filter:
            // this preserves the previous sampling, border and antialiasing.
            projectedLayer = decoratedLayer()
        } else {
            // Every screen sublayer shares the exact same authored quad. Solve
            // its 8×8 homography once, then reuse it for native pixels, chrome,
            // border and an attached cursor.
            let projectionMapping = projectionMapping(
                projectedQuad: scene.projectedQuad,
                canvasHeight: canvasRect.height
            )
            // Clip rounded corners in native source coordinates before the
            // single perspective pass. Projecting a second full-card mask
            // would add another perspective kernel in full-resolution preview.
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
                   attachedCursor: attachedCursor,
                   mapping: projectionMapping,
                   canvasRect: canvasRect
               ) {
                // Window/device chrome is structural, not an overlay. Lower it,
                // the recorded pixels, border and attached cursor into one
                // native-resolution card, then run exactly one perspective
                // transform. Separate perspective passes share coordinates but
                // can still produce antialiased seams along a tilted edge.
                projectedLayer = unifiedCard
            } else if let directSource = directPerspectiveTransform(
                nativeClippedSource,
                canonicalDestinationRect: transformed.extent,
                projectionRect: projectionRect,
                mapping: projectionMapping
            ) {
                // PRE-006 / EXP-001: the recorded pixels travel from their native
                // crop straight to the final 3D quad. The former path first enlarged
                // them into `finalRect`, blended chrome/border/cursor, then sampled
                // that raster a second time through the perspective filter. Text and
                // one-pixel UI edges therefore became pale and soft in both full
                // preview and export. Masks and vector decoration may be projected
                // independently; the screen texture itself must be sampled once.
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
                if let cursor = attachedCursor,
                   let projectedCursor = perspectiveTransform(
                       cursor.image,
                       sourceRect: projectionRect,
                       contentExtent: cursor.footprint,
                       mapping: projectionMapping
                   ) {
                    projected = projectedCursor.composited(over: projected)
                }
                projectedLayer = projected
            } else {
                // Invalid or degenerate authored geometry must never blank a
                // recording. Falling back to the canonical 2D layer is safer
                // than returning an empty Core Image graph.
                projectedLayer = decoratedLayer()
            }
        }

        var screenLayer = projectedLayer
        if let shadow = scene.shadow, shadow.opacity > 0 {
            let shadowMask: CIImage
            if identityProjection {
                // This is exactly the former 2D shadow source. The projected
                // path below instead derives its shadow from post-warp alpha.
                shadowMask = projectionMask()
            } else {
                shadowMask = alphaMask(projectedLayer)
            }
            let translatedShadow = blurredShadowMask(
                shadowMask,
                radius: shadow.radius,
                offset: shadow.offset
            )
            let shadowLayer = coloredLayer(
                color: CIColor(shadow.color, alpha: shadow.opacity),
                mask: translatedShadow,
                canvasRect: canvasRect
            )
            screenLayer = projectedLayer.composited(over: shadowLayer)
        }
        // Do not expand a small opening card back into a transparent 5K
        // image before the caller applies its entrance opacity. Projection,
        // attached decoration and the complete Gaussian support are retained
        // until this final, existing canvas boundary.
        let visibleExtent = screenLayer.extent.intersection(canvasRect)
        guard !visibleExtent.isEmpty, !visibleExtent.isNull else {
            return CIImage(color: .clear).cropped(to: .zero)
        }
        return screenLayer
            .composited(over: background.cropped(to: visibleExtent))
            .cropped(to: visibleExtent)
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
        // The foreground owns the visible edge of a below-graphics aperture.
        // Extend just the masked pixels, keeping the crop and framing exact.
        // Interpolating bleed to zero exposed the wallpaper in fractional
        // edge pixels during the last few frames of a fullscreen handoff.
        let bleed = scene.usesCircularCorners ? 3 * max(1, min(canvasRect.width, canvasRect.height) / 1080) : 0
        let underlayRect = contentRect.insetBy(dx: -bleed, dy: -bleed)
        let underlayRadius = scene.cornerRadius + bleed
        let transparent = CIImage(color: .clear).cropped(to: underlayRect)
        func mask(_ rect: CGRect, radius: CGFloat) -> CIImage {
            // CSS border-radius uses circular arcs. A native continuous corner
            // with the same radius can still uncover the foreground aperture.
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
            let shadowMask = blurredShadowMask(
                borderOuterMask,
                radius: shadow.radius,
                offset: shadow.offset
            )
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

        let normalizedSource = normalized(CameraBeautyRenderer.apply(to: source, settings: scene.beauty, tracking: tracking))
        guard let fill = scene.contentFill ?? CameraContentFill.layout(
            sourceWidth: normalizedSource.extent.width,
            sourceHeight: normalizedSource.extent.height,
            target: scene.rect, focus: scene.sourceFocus, contentScale: scene.contentScale
        ) else { return background }
        // `cameraDisplaySize` comes from the track contract, while the decoded
        // CIImage can expose a slightly different extent after clean-aperture
        // handling or letterbox cropping. Scaling the whole decoded extent by
        // the track-derived factor leaves a transparent strip whenever those
        // sizes differ. Map the normalized visible source aperture onto the
        // actual decoded extent first, then fill the target exactly.
        guard let sourceCrop = cameraSourceCropRect(
            sourceExtent: normalizedSource.extent,
            layout: fill
        ) else { return background }
        let scaleX = contentRect.width / sourceCrop.width
        let scaleY = contentRect.height / sourceCrop.height
        // Keep neighbouring source pixels for the resampling footprint. Cropping
        // a fractional aperture before scaling it would bake transparency into its edges.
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

    /// Converts the track-authored, top-left visible aperture into the actual
    /// Core Image extent delivered for this frame. Ratios are intentional:
    /// clean-aperture and decoder extents need not equal the track natural size.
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


    /// The tolerance is intentionally sub-pixel. Authored zero rotations are
    /// mathematically exact, while negligible floating-point residue from an
    /// animation endpoint should not introduce an extra resampling pass.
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

    /// Maps `sourceRect` to `projectedQuad`. `contentExtent` may extend beyond
    /// the screen rectangle (border/cursor); its destination corners are
    /// extrapolated with the same homography so those pixels are not clipped.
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

    /// Samples native recorded pixels once into a canonical sub-rectangle of
    /// the projected screen card. `canonicalDestinationRect` is expressed in
    /// the same pre-projection coordinates as `projectionRect`; the input image
    /// remains at source resolution until Core Image evaluates this warp.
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

    /// Builds screen pixels and authored chrome in the decoded screen's native
    /// coordinate density before a single perspective pass. This avoids both
    /// the seam caused by separately warped layers and the quality loss of
    /// first rasterizing a zoomed screen into the output-canvas resolution.
    private nonisolated static func unifiedDecoratedPerspectiveTransform(
        nativeSource: CIImage,
        canvasToNative: CGAffineTransform,
        projectionRect: CGRect,
        chromeScene decoration: FrameScreenDecoration,
        projectionCornerRadius: Double,
        borderWidth: Double,
        borderColor: HexColor,
        borderOpacity: Double,
        attachedCursor: SharedFrameCursorLayer?,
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
        // Generate the complete chrome directly in the decoded screen's native
        // coordinate space. Building it first in the zoomed canvas coordinate
        // space made a 4× target allocate a roughly 16× larger intermediate
        // during every position/tilt drag, only to shrink that layer back here.
        // Native card dimensions are independent of target scale; dragging now
        // changes only the final homography.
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

        if let attachedCursor {
            let cursorRect = attachedCursor.footprint
            let nativeCursorRect = cursorRect
                .applying(canvasToNative)
                .standardized
            if nativeCursorRect.width > 0, nativeCursorRect.height > 0 {
                let nativeCursor = attachedCursor.image
                    .cropped(to: cursorRect)
                    .transformed(by: canvasToNative)
                    .cropped(to: nativeCursorRect)
                card = nativeCursor.composited(over: card)
                footprint = footprint.union(nativeCursorRect)
            }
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

    /// Projective mapping from unit-square Core Image coordinates into the
    /// destination quadrilateral. Solving the eight homography coefficients
    /// lets the renderer extrapolate the same transform to an outer border or
    /// a cursor whose sprite reaches beyond the screen rectangle.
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
            // Closed-form Heckbert unit-square-to-quad homography (stack-only, zero heap allocations).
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
        offset: CompositionPoint
    ) -> CIImage {
        let translated = mask.transformed(
            by: CGAffineTransform(
                translationX: offset.x,
                y: -offset.y
            )
        )
        guard radius > 0.01 else { return translated }
        let minEdge = min(translated.extent.width, translated.extent.height)
        // Large Gaussian blurs (40–110 px at 4K/5K) are low-pass bandlimited;
        // downsampling the alpha mask before blurring preserves visual softness
        // while cutting GPU blur cost by 4x–16x.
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
        return translated
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: radius * scale]
            )
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    /// Bandlimited Gaussian blur: downsamples before blurring when radius > 8px
    /// so 4K/5K wallpaper, camera, and backdrop blurs run 4×–16× faster on GPU
    /// with virtually identical perceptual output.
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
        // A masked color is transparent outside the mask. Keeping the whole
        // canvas as its extent makes a small camera shadow, border, or chrome
        // control travel through subsequent filters as a full-resolution layer.
        // Restrict only that known-clear area; mask density and blur support
        // remain unchanged, and the caller still owns its original canvas clip.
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
