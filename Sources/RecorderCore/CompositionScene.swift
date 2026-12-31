import Foundation

public struct CompositionRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

public struct CompositionPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ScreenSceneEvaluation: Equatable, Sendable {
    public var fittedRect: CompositionRect
    public var baseRect: CompositionRect
    public var finalRect: CompositionRect
    public var manualScale: Double
    public var rotationX: Double
    public var rotationY: Double
    public var rotationZ: Double
    public var perspective: Double
    public var projectionAnchor: NormalizedPoint
    public var finalCornerRadius: Double
    public var finalBorderWidth: Double
    public var zoom: ZoomSample
    public var viewport: ZoomViewportTransform
    var optics = ScreenMotionOptics()

    func projectedQuad(in rect: CompositionRect, extraPitch: Double = 0, extraYaw: Double = 0,
                       extraPerspective: Double = 0) -> ProjectedScreenQuad {
        let anchor = CompositionPoint(x: finalRect.x + finalRect.width * projectionAnchor.x,
                                      y: finalRect.y + finalRect.height * projectionAnchor.y)
        let tilt: ScreenProjection.Tilt
        if let blend = optics.tiltTransition {
            func axes(_ state: ScreenMotionState) -> ScreenProjection.Tilt {
                .init(pitch: state.rotationX + extraPitch, yaw: state.rotationY + extraYaw,
                      perspective: state.perspective + extraPerspective)
            }
            tilt = axes(blend.from).blended(to: axes(blend.to), fraction: blend.fraction)
        } else {
            tilt = .init(pitch: rotationX + extraPitch, yaw: rotationY + extraYaw,
                         perspective: perspective + extraPerspective)
        }
        return ScreenProjection.project(rect: rect, tilt: tilt, rotationZ: rotationZ, anchor: anchor)
    }
}

public struct ScreenDecorationInsets: Equatable, Sendable {
    public var top: Double
    public var right: Double
    public var bottom: Double
    public var left: Double

    public init(top: Double = 0, right: Double = 0, bottom: Double = 0, left: Double = 0) {
        self.top = max(top, 0)
        self.right = max(right, 0)
        self.bottom = max(bottom, 0)
        self.left = max(left, 0)
    }

    public static let zero = ScreenDecorationInsets()
}

public enum ScreenFrameGeometry {
    public static func decorationInsetsAtScaleOne(
        style: ScreenFrameStyle,
        frameScale: Double,
        toolbarScale: Double = 1,
        fittedWidth: Double,
        fittedHeight: Double,
        styleScale: Double
    ) -> ScreenDecorationInsets {
        guard style != .none else { return .zero }
        let safeStyleScale = max(styleScale, 0.000_1)
        let authoredFrameScale = min(max(frameScale, 0.6), 1.6)
        let authoredToolbarScale = min(max(toolbarScale, 0.65), 1.6)
        let visualScale = safeStyleScale * authoredFrameScale
        switch style {
        case .none:
            return .zero
        case .windowLight, .windowDark, .browserLight, .browserDark:
            let idealHeight = 46 * visualScale * authoredToolbarScale
            return ScreenDecorationInsets(top: min(
                max(idealHeight, 4 * safeStyleScale),
                max(max(fittedHeight, 0) * 0.25, 4 * safeStyleScale)
            ))
        case .devicePhone, .devicePhonePortrait, .devicePhoneLandscape:
            let shortEdge = max(min(fittedWidth, fittedHeight), 1)
            let bezel = min(max(shortEdge * 0.036 * authoredFrameScale, 2 * safeStyleScale), shortEdge * 0.08)
            return ScreenDecorationInsets(top: bezel, right: bezel, bottom: bezel, left: bezel)
        case .deviceTablet, .deviceTabletPortrait, .deviceTabletLandscape:
            let shortEdge = max(min(fittedWidth, fittedHeight), 1)
            let bezel = min(max(shortEdge * 0.046 * authoredFrameScale, 2 * safeStyleScale), shortEdge * 0.09)
            return ScreenDecorationInsets(top: bezel, right: bezel, bottom: bezel, left: bezel)

        }
    }

}

public struct CameraSceneEvaluation: Equatable, Sendable {
    public init(rect: CompositionRect, cornerRadius: Double, borderWidth: Double, opacity: Double) {
        self.rect = rect
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.opacity = opacity
    }

    public var rect: CompositionRect
    public var cornerRadius: Double
    public var borderWidth: Double
    public var opacity: Double
}

public struct CompositionSceneEvaluation: Equatable, Sendable {
    public var screen: ScreenSceneEvaluation
    public var camera: CameraSceneEvaluation?
}

public enum CompositionSceneEvaluator {
    public static func canonicalStyleScale(
        canvasWidth: Double,
        canvasHeight: Double
    ) -> Double {
        max(min(canvasWidth, canvasHeight), 1) / 1080
    }

    private static let motionTrackCache = MotionTrackCacheStore()

    public static func evaluate(
        project: RecorderProject,
        time: TimeInterval,
        canvasWidth: Double,
        canvasHeight: Double,
        sourceAspectRatio: Double,
        layoutAspectRatio: Double? = nil,
        cameraAspectRatio: Double? = nil,
        styleScale: Double = 1,
        automaticZoomFocus: NormalizedPoint? = nil,
        inheritedAutomaticZoomFocus: NormalizedPoint? = nil,
        reanchorAutomaticEntry: Bool = false,
        automaticScreenMotionFocus: NormalizedPoint? = nil,
        inheritedAutomaticScreenMotionFocus: NormalizedPoint? = nil,
        zoomTrack: ZoomAnimationTrack? = nil,
        screenMotionTrack: ScreenMotionTrack? = nil,
        cameraMotionTrack: CameraMotionTrack? = nil,
        cameraMotionBase: CameraMotionSample? = nil,
        zoomMotion: MotionStyle? = nil,
        spatialMotion: MotionStyle? = nil,
        matchedRegion: NormalizedCrop? = nil
    ) -> CompositionSceneEvaluation {
        let width = max(canvasWidth, 2)
        let height = max(canvasHeight, 2)
        let scale = max(styleScale, 0.000_1)
        let crop = project.canvas.crop.clamped()
        let croppedAspect = max(sourceAspectRatio * crop.width / crop.height, 0.01)
        let maximumPadding = min(width, height) * 0.42
        let padding = min(max(project.canvas.padding * scale, 0), maximumPadding)
        let availableWidth = max(width - padding * 2, 2)
        let availableHeight = max(height - padding * 2, 2)
        let canvasAspect = layoutAspectRatio ?? (width / height)
        let fullBleed = padding == 0 && project.canvas.screenFrame == .none
            && abs(croppedAspect / canvasAspect - 1) < 1e-9
        let heightAtCanvasWidth = availableWidth / croppedAspect
        let fittedHeight = fullBleed ? max(heightAtCanvasWidth, availableHeight) : min(heightAtCanvasWidth, availableHeight)
        let fittedWidth = fittedHeight * croppedAspect
        let fittedRect = CompositionRect(
            x: (width - fittedWidth) / 2,
            y: (height - fittedHeight) / 2,
            width: fittedWidth,
            height: fittedHeight
        )

        let sampleTime = time.isFinite ? max(time, 0) : 0
        let baseScreenMotion = ScreenMotionState(
            position: project.canvas.contentPosition,
            scale: project.canvas.contentScale
        )
        let borderWidthAtScaleOne = min(max(project.canvas.borderWidth, 0), 60) * scale
        let decorationInsetsAtScaleOne = ScreenFrameGeometry.decorationInsetsAtScaleOne(
            style: project.canvas.screenFrame,
            frameScale: project.canvas.screenFrameScale,
            toolbarScale: project.canvas.screenFrameToolbarScale,
            fittedWidth: fittedRect.width,
            fittedHeight: fittedRect.height,
            styleScale: scale
        )
        let resolvedScreenMotionTrack = screenMotionTrack ?? motionTrackCache.screenTrack(
            for: project.timeline.screenMotionClips
        )
        let anchorViewport = ScreenAnchorViewport(
            canvasWidth: width,
            canvasHeight: height,
            fittedWidth: fittedRect.width,
            fittedHeight: fittedRect.height,
            borderWidthAtScaleOne: borderWidthAtScaleOne,
            decorationTopAtScaleOne: decorationInsetsAtScaleOne.top,
            decorationRightAtScaleOne: decorationInsetsAtScaleOne.right,
            decorationBottomAtScaleOne: decorationInsetsAtScaleOne.bottom,
            decorationLeftAtScaleOne: decorationInsetsAtScaleOne.left
        )
        let recordingZoom = zoomTrack?.forTarget(.recording) ?? ZoomAnimationTrack(project.zoomAnimations).forTarget(.recording)
        let zoomMotion = zoomMotion ?? project.motion.withShotLens(
            recordingZoom.authoredShots(at: sampleTime).map { project.recordingLens(for: $0.current) })
        let spatialMotion = spatialMotion ?? project.motion.withShotLens(
            resolvedScreenMotionTrack.lastStartedClip(at: sampleTime).map { project.recordingLens(for: $0) })
        let junction = resolvedScreenMotionTrack.junction(at: sampleTime, zooms: recordingZoom)
        let handoff = junction == nil && zoomMotion.lens.mode == .continuous ? resolvedScreenMotionTrack.handoff(
            at: sampleTime, to: recordingZoom, base: baseScreenMotion, viewport: anchorViewport,
            focus: automaticScreenMotionFocus) : nil
        let blending = junction?.isBlending(at: sampleTime) == true
        let screenMotionSample: ScreenMotionSample
        if let junction, blending {
            let weight = junction.spatialWeight(at: sampleTime, zoomStyle: zoomMotion, spatialStyle: spatialMotion)
            screenMotionSample = ScreenMotionTrack.junctionSample(junction, base: baseScreenMotion,
                viewport: anchorViewport, focus: automaticScreenMotionFocus, spatialWeight: weight)
        } else if junction?.entering3D == false {
            screenMotionSample = ScreenMotionTrack.restingSample(baseScreenMotion, viewport: anchorViewport)
        } else {
            screenMotionSample = handoff?.0 ?? resolvedScreenMotionTrack.sampleLayout(
                at: sampleTime, base: baseScreenMotion, motion: spatialMotion, anchorViewport: anchorViewport,
                automaticFocus: automaticScreenMotionFocus,
                inheritedAutomaticFocus: inheritedAutomaticScreenMotionFocus
            )
        }
        func placedRect(_ sample: ScreenMotionSample) -> CompositionRect {
            let size = min(max(sample.state.scale, 0.2), 4)
            let w = fittedRect.width * size, h = fittedRect.height * size
            let border = borderWidthAtScaleOne * size
            let x = sample.state.position.x.isFinite ? sample.state.position.x : 0.5
            let y = sample.state.position.y.isFinite ? sample.state.position.y : 0.5
            let dx = sample.manualOffset?.x ?? (x - 0.5) * (width - w - 2 * border)
            let dy = sample.manualOffset?.y ?? (y - 0.5) * (height - h - 2 * border)
            return CompositionRect(x: fittedRect.midX - w / 2 + dx, y: fittedRect.midY - h / 2 + dy,
                                   width: w, height: h)
        }
        func coverage(_ rect: CompositionRect) -> CompositionRect? {
            let tolerance = max(width, height) * 0.000_000_001
            guard project.canvas.screenFrame == .none, rect.x <= tolerance, rect.y <= tolerance,
                  rect.x + rect.width >= width - tolerance,
                  rect.y + rect.height >= height - tolerance else { return nil }
            return CompositionRect(x: -rect.x / rect.width, y: -rect.y / rect.height,
                                   width: width / rect.width, height: height / rect.height)
        }
        let screenMotion = screenMotionSample.state
        let manualScale = min(max(screenMotion.scale, 0.2), 4)
        let baseBorderWidth = borderWidthAtScaleOne * manualScale
        let baseRect = placedRect(screenMotionSample)
        let hasSpatialPose = junction?.entering3D != false && resolvedScreenMotionTrack.activeClip(at: sampleTime) != nil
        let visibleRect = hasSpatialPose ? nil : coverage(baseRect)
        var cornerWeight = visibleRect == nil ? 1.0 : 0.0
        var zoom = recordingZoom.sample(
            at: sampleTime, motion: zoomMotion, automaticFocus: automaticZoomFocus,
            inheritedAutomaticFocus: inheritedAutomaticZoomFocus,
            reanchorAutomaticEntry: reanchorAutomaticEntry, matchedRegion: matchedRegion
        )
        let viewport: ZoomViewportTransform
        if let junction, blending {
            let clip = junction.zoom
            let fraction = 1 - screenMotionSample.optics.strength
            let focus = ZoomInterpolator.automaticTargetFocus(for: clip, automaticFocus: automaticZoomFocus)
            var full = ZoomSample(scale: clip.scale, focus: focus, framingProgress: 1)
            if zoomMotion.lens.mode == .continuous, clip.usesRecordingLens { full.trackingScale = clip.scale }
            let resting = ScreenMotionTrack.restingSample(baseScreenMotion, viewport: anchorViewport)
            let flatCoverage = coverage(placedRect(resting))
            let endpoint = ZoomViewportTransform.make(from: full, crop: crop, covering: flatCoverage)
            let travel = fraction * baseScreenMotion.scale / manualScale
            zoom = ZoomSample(scale: 1 + (endpoint.scale - 1) * travel, focus: focus, framingProgress: fraction)
            viewport = ZoomViewportTransform(scale: zoom.scale, translation: .init(
                x: endpoint.translation.x * travel, y: endpoint.translation.y * travel))
            cornerWeight = flatCoverage == nil ? 1 : 1 - fraction
        } else {
            if junction?.entering3D == true {
                zoom = ZoomSample(scale: 1, focus: .init(x: 0.5, y: 0.5))
            } else if let (_, progress) = handoff, let clip = recordingZoom.activeClip(at: sampleTime) {
                zoom.scale = 1 + (clip.scale - 1) * progress * baseScreenMotion.scale / manualScale
                zoom.framingProgress = progress
                zoom.trackingScale = clip.scale
            }
            viewport = ZoomViewportTransform.make(from: zoom, crop: crop, covering: visibleRect)
        }
        let decorationGrowth = manualScale * (viewport.scale - 1) / 2
        let finalRect = CompositionRect(
            x: baseRect.midX - baseRect.width * viewport.scale / 2
                + viewport.translation.x * baseRect.width
                + (decorationInsetsAtScaleOne.left - decorationInsetsAtScaleOne.right)
                    * decorationGrowth,
            y: baseRect.midY - baseRect.height * viewport.scale / 2
                + viewport.translation.y * baseRect.height
                + (decorationInsetsAtScaleOne.top - decorationInsetsAtScaleOne.bottom)
                    * decorationGrowth,
            width: baseRect.width * viewport.scale,
            height: baseRect.height * viewport.scale
        )
        let screen = ScreenSceneEvaluation(
            fittedRect: fittedRect,
            baseRect: baseRect,
            finalRect: finalRect,
            manualScale: manualScale,
            rotationX: min(max(screenMotion.rotationX, -89), 89),
            rotationY: min(max(screenMotion.rotationY, -89), 89),
            rotationZ: screenMotion.rotationZ,
            perspective: min(max(screenMotion.perspective, 0), 2),
            projectionAnchor: screenMotionSample.projectionAnchor,
            finalCornerRadius: cornerWeight * max(project.canvas.cornerRadius, 0)
                * scale * manualScale * viewport.scale,
            finalBorderWidth: baseBorderWidth * viewport.scale,
            zoom: zoom,
            viewport: viewport,
            optics: screenMotionSample.optics
        )

        let camera = cameraAspectRatio.map { aspectRatio in
            let baseCameraMotion = CameraMotionState(base: project.camera)
            let cameraMotion = (cameraMotionTrack ?? motionTrackCache.cameraTrack(
                for: project.timeline.cameraMotionClips
            )).sample(
                at: sampleTime,
                base: baseCameraMotion,
                cameraAspectRatio: aspectRatio,
                canvasAspectRatio: width / height,
                motion: project.motion,
                baseSample: cameraMotionBase
            )
            return evaluateCamera(
                style: project.camera,
                motion: cameraMotion,
                screenZoomScale: zoom.scale,
                canvasWidth: width,
                canvasHeight: height,
                styleScale: scale
            )
        }
        return CompositionSceneEvaluation(screen: screen, camera: camera)
    }

    public static func evaluateCamera(
        style: CameraStyle,
        motion sample: CameraMotionSample,
        screenZoomScale: Double,
        canvasWidth: Double,
        canvasHeight: Double,
        styleScale: Double = 1
    ) -> CameraSceneEvaluation {
        let width = max(canvasWidth, 2)
        let height = max(canvasHeight, 2)
        let base = min(width, height)
        let zoomProgress = min(max((screenZoomScale - 1) / 0.565, 0), 1)
        let zoomScale = 1 + (style.scaleDuringZoom - 1) * zoomProgress
        let preferredCameraHeight = min(
            max(base * sample.size * zoomScale, 72 * max(styleScale, 0.000_1)),
            base * 1.2
        )
        let preferredCameraWidth = preferredCameraHeight * max(sample.aspectRatio, 0.01)
        let fitScale = min(
            1,
            width * 1.2 / max(preferredCameraWidth, 0.000_1),
            height * 1.2 / max(preferredCameraHeight, 0.000_1)
        )
        let cameraWidth = preferredCameraWidth * fitScale
        let cameraHeight = preferredCameraHeight * fitScale
        let positionX = min(max(sample.position.x, 0), 1)
        let positionY = min(max(sample.position.y, 0), 1)
        let insetX = cameraEdgeInset(canvas: width, camera: cameraWidth, base: base, style: style, styleScale: styleScale)
        let insetY = cameraEdgeInset(canvas: height, camera: cameraHeight, base: base, style: style, styleScale: styleScale)
        let shapedRect = CompositionRect(
            x: insetX + positionX * (width - cameraWidth - insetX * 2),
            y: insetY + positionY * (height - cameraHeight - insetY * 2),
            width: cameraWidth,
            height: cameraHeight
        )
        let fullscreenProgress = min(max(sample.fullscreenProgress, 0), 1)
        let rect = CompositionRect(
            x: mix(shapedRect.x, 0, fullscreenProgress),
            y: mix(shapedRect.y, 0, fullscreenProgress),
            width: mix(shapedRect.width, width, fullscreenProgress),
            height: mix(shapedRect.height, height, fullscreenProgress)
        )
        let radius = min(rect.width, rect.height)
            * min(max(sample.cornerFraction, 0), 0.5)
        return CameraSceneEvaluation(
            rect: rect,
            cornerRadius: radius,
            borderWidth: min(max(style.borderWidth, 0), 18)
                * max(styleScale, 0.000_1)
                * (1 - fullscreenProgress),
            opacity: min(max(sample.opacity, 0), 1)
        )
    }

    public static func cameraEdgeInset(
        canvas: Double,
        camera: Double,
        base: Double,
        style: CameraStyle,
        styleScale: Double = 1
    ) -> Double {
        let scale = max(styleScale, 0.000_1)
        let border = min(max(style.borderWidth, 0), 18) * scale
        let wanted = base * 0.035 + border
        return min(wanted, max((canvas - camera) / 2, 0))
    }

    private static func mix(_ from: Double, _ to: Double, _ progress: Double) -> Double {
        from + (to - from) * progress
    }
}

private final class MotionTrackCacheStore: @unchecked Sendable {
    private let lock = NSLock()
    private var screenEntries: [(key: [ScreenMotionClip], track: ScreenMotionTrack)] = []
    private var cameraEntries: [(key: [CameraMotionClip], track: CameraMotionTrack)] = []

    func screenTrack(for clips: [ScreenMotionClip]) -> ScreenMotionTrack {
        lock.lock()
        defer { lock.unlock() }
        if let entry = screenEntries.first(where: { $0.key == clips }) {
            return entry.track
        }
        let track = ScreenMotionTrack(clips)
        screenEntries.insert((clips, track), at: 0)
        if screenEntries.count > 4 { screenEntries.removeLast() }
        return track
    }

    func cameraTrack(for clips: [CameraMotionClip]) -> CameraMotionTrack {
        lock.lock()
        defer { lock.unlock() }
        if let entry = cameraEntries.first(where: { $0.key == clips }) {
            return entry.track
        }
        let track = CameraMotionTrack(clips)
        cameraEntries.insert((clips, track), at: 0)
        if cameraEntries.count > 4 { cameraEntries.removeLast() }
        return track
    }
}
