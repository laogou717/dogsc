import Foundation

/// Backend-neutral size used by the immutable frame contract.
public struct CompositionSize: Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public var shortEdge: Double { min(width, height) }
}

/// Explicit color intent for every preview and export frame. Render backends
/// may use different APIs, but they must not choose device-dependent defaults.
public enum FrameColorSpace: String, Equatable, Sendable {
    case linearSRGB
    case sRGB
}

public struct FrameColorContract: Equatable, Sendable {
    public var workingSpace: FrameColorSpace
    public var outputSpace: FrameColorSpace
    public var isHDR: Bool

    public init(
        workingSpace: FrameColorSpace = .linearSRGB,
        outputSpace: FrameColorSpace = .sRGB,
        isHDR: Bool = false
    ) {
        self.workingSpace = workingSpace
        self.outputSpace = outputSpace
        self.isHDR = isHDR
    }

    /// Desktop SDR is captured through ScreenCaptureKit's explicit sRGB
    /// conversion. Rec.709 and sRGB share the same primaries but not the same
    /// transfer curve, so the transfer intent must not be collapsed to
    /// "Rec.709" and later changed by metadata alone.
    public static let sdrDesktop = FrameColorContract()
}

public struct FrameShadow: Equatable, Sendable {
    public var color: HexColor
    public var opacity: Double
    public var radius: Double
    /// Top-left-origin canvas coordinates; positive Y moves the shadow down.
    public var offset: CompositionPoint

    public init(
        color: HexColor = .black,
        opacity: Double,
        radius: Double,
        offset: CompositionPoint
    ) {
        self.color = color
        self.opacity = min(max(opacity, 0), 1)
        self.radius = max(radius, 0)
        self.offset = offset
    }
}

public struct FrameBackgroundScene: Equatable, Sendable {
    public var source: BackgroundSource
    /// Blur radius in output-canvas pixels.
    public var blurRadius: Double
    public var patternScale: Double
    public var patternOpacity: Double

    public init(
        source: BackgroundSource,
        blurRadius: Double,
        patternScale: Double = 1.0,
        patternOpacity: Double = 1.0
    ) {
        self.source = source
        self.blurRadius = max(blurRadius, 0)
        self.patternScale = max(patternScale, 0.1)
        self.patternOpacity = min(max(patternOpacity, 0), 1)
    }
}

public enum FrameScreenChromeKind: Equatable, Sendable {
    case window
    case browser
    case devicePhonePortrait
    case devicePhoneLandscape
    case deviceTabletPortrait
    case deviceTabletLandscape

    public var isDevice: Bool {
        switch self {
        case .window, .browser: false
        case .devicePhonePortrait, .devicePhoneLandscape,
             .deviceTabletPortrait, .deviceTabletLandscape: true
        }
    }

    public var isPhone: Bool {
        self == .devicePhonePortrait || self == .devicePhoneLandscape
    }

}

/// Fully evaluated vector chrome. Geometry is expressed in the same top-left
/// canvas coordinates as the screen, so the single renderer can draw it before
/// applying the screen's 3D projection.
public struct FrameScreenChromeScene: Equatable, Sendable {
    public var kind: FrameScreenChromeKind
    public var outerRect: CompositionRect
    public var toolbarRect: CompositionRect
    public var contentRect: CompositionRect
    public var outerCornerRadius: Double
    public var contentCornerRadius: Double
    public var surfaceColor: HexColor
    public var toolbarColor: HexColor
    public var separatorColor: HexColor
    public var fieldColor: HexColor
    public var glyphColor: HexColor
    public var title: String
    public var browserAddress: String

    public init(
        kind: FrameScreenChromeKind,
        outerRect: CompositionRect,
        toolbarRect: CompositionRect,
        contentRect: CompositionRect? = nil,
        outerCornerRadius: Double,
        contentCornerRadius: Double = 0,
        surfaceColor: HexColor,
        toolbarColor: HexColor,
        separatorColor: HexColor,
        fieldColor: HexColor,
        glyphColor: HexColor,
        title: String = "",
        browserAddress: String = ""
    ) {
        self.kind = kind
        self.outerRect = outerRect
        self.toolbarRect = toolbarRect
        self.contentRect = contentRect ?? outerRect
        self.outerCornerRadius = max(outerCornerRadius, 0)
        self.contentCornerRadius = max(contentCornerRadius, 0)
        self.surfaceColor = surfaceColor
        self.toolbarColor = toolbarColor
        self.separatorColor = separatorColor
        self.fieldColor = fieldColor
        self.glyphColor = glyphColor
        self.title = String(title.prefix(120))
        self.browserAddress = String(browserAddress.prefix(240))
    }
}

/// Decorations are deliberately evaluated into `FrameScene`. The renderer
/// never reads `CanvasStyle` or chooses a visual preset on its own.
public enum FrameScreenDecoration: Equatable, Sendable {
    case none
    case chrome(FrameScreenChromeScene)

    public var projectionRect: CompositionRect? {
        switch self {
        case .none: nil
        case let .chrome(chrome): chrome.outerRect
        }
    }
}

public struct FrameMosaicScene: Equatable, Sendable {
    public var sourceRect: NormalizedOverlayRect
    public var cornerRadius: Double
    public var style: MosaicEffectStyle
    public var intensity: Double
    public var spotlightDimming: Double
    /// Eased visibility shared by blur or spotlight dimming during interval edges.
    public var transitionProgress: Double

    public init(
        sourceRect: NormalizedOverlayRect,
        cornerRadius: Double,
        style: MosaicEffectStyle,
        intensity: Double,
        spotlightDimming: Double = 0.22,
        transitionProgress: Double = 1
    ) {
        self.sourceRect = sourceRect.clamped()
        self.cornerRadius = min(max(cornerRadius.isFinite ? cornerRadius : 0, 0), 0.5)
        self.style = style
        self.intensity = min(max(intensity.isFinite ? intensity : 0.5, 0), 1)
        self.spotlightDimming = min(
            max(spotlightDimming.isFinite ? spotlightDimming : 0.22, 0),
            0.75
        )
        self.transitionProgress = min(
            max(transitionProgress.isFinite ? transitionProgress : 1, 0),
            1
        )
    }
}

/// A treatment of the entire programme picture, before final subtitles.
/// Its clock is the output clock, including after seeks and source cuts.
public struct FrameOpening: Equatable, Sendable {
    public let preset: OpeningSequencePreset
    public let phase: Double
    public let focus: NormalizedPoint
    public let headline: String

    public init?(sequence: OpeningSequence, time: Double, focus: NormalizedPoint = .init(x: 0.5, y: 0.5)) {
        guard sequence.isEnabled, sequence.preset.isEditorial, time >= 0, time < sequence.duration else { return nil }
        let text = (sequence.headline ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        headline = String(text.prefix(32))
        preset = sequence.preset == .headline && text.isEmpty ? .spotlight : sequence.preset
        self.focus = focus
        phase = time / sequence.duration
    }

    public func ramp(_ start: Double, _ end: Double) -> Double {
        RecordingLens.ease.value(at: min(1, max(0, (phase - start) / (end - start))))
    }
}

public struct FrameScreenScene: Equatable, Sendable {
    public var opening: FrameOpening?
    public var sourceCrop: NormalizedCrop
    public var mediaTransform: MediaRotation.Transform?
    public var baseRect: CompositionRect
    public var finalRect: CompositionRect
    public var projectedQuad: ProjectedScreenQuad
    public var cornerRadius: Double
    public var borderWidth: Double
    public var borderColor: HexColor
    public var borderOpacity: Double
    public var shadow: FrameShadow?
    public var decoration: FrameScreenDecoration
    public var mosaics: [FrameMosaicScene]
    public var opacity: Double
    /// Normalized pivot point in `finalRect` used for 3D perspective rotation
    /// and on-canvas anchor editing.
    public var projectionAnchor: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5)
    /// Live resolved source-space zoom focus point for on-canvas zoom puck editing.
    public var zoomFocus: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5)
    /// The optical centre for framing effects stays independent of depth of field.
    public var lensCenter: CompositionPoint?
    public var focalPoint: CompositionPoint?
    /// Direction of the sharp strip in projected canvas radians (positive y down).
    public var focusBandAngle: Double?
    public var texture: LensTexture = .none
    public var textureAmount = 0.0
    public var scanlineStrength = 0.5
    public var exposure: ScreenExposure?
    public var vignette: Double = 0
    public var fieldBlur: Double = 0
    public var focusBlur: Double = 0
    public var zoomBlur: Double = 0
    public var motionBlur = CompositionPoint(x: 0, y: 0)
    /// EDT-054: an inserted video fills the screen frame (cover), since its
    /// aspect differs from the recording the frame is shaped for.
    public var fillsFrame = false
    /// The source keeps its own aspect while the surrounding card morphs.
    public var contentAspectRatio: Double? = nil

    public var sourceContentRect: CompositionRect {
        guard let aspect = contentAspectRatio, aspect > 0 else { return finalRect }
        let fitsWidth = (aspect >= finalRect.width / max(finalRect.height, 0.001)) != fillsFrame
        let width = fitsWidth ? finalRect.width : finalRect.height * aspect
        let height = fitsWidth ? finalRect.width / aspect : finalRect.height
        return CompositionRect(x: finalRect.x + (finalRect.width - width) / 2,
            y: finalRect.y + (finalRect.height - height) / 2, width: width, height: height)
    }

    /// Source-normalized points stay in original media coordinates on disk.
    public func contentPoint(forSource point: NormalizedPoint) -> NormalizedPoint {
        let crop = sourceCrop.clamped()
        let local = NormalizedPoint(x: (point.x - crop.x) / crop.width, y: (point.y - crop.y) / crop.height)
        return mediaTransform?.forward(local) ?? local
    }

    public func sourcePoint(forContent point: NormalizedPoint) -> NormalizedPoint {
        let crop = sourceCrop.clamped()
        let local = mediaTransform?.inverse(point) ?? point
        return .init(x: crop.x + local.x * crop.width, y: crop.y + local.y * crop.height)
    }

    /// The cursor and the sharp plane share this source-to-screen transform.
    func pointerOnScreenPlane(_ location: NormalizedPoint) -> CompositionPoint? {
        let point = contentPoint(forSource: location)
        let u = point.x, v = point.y
        guard (0...1).contains(u), (0...1).contains(v) else { return nil }
        let content = sourceContentRect
        return CompositionPoint(x: content.x + u * content.width, y: content.y + v * content.height)
    }

    public var projectionRect: CompositionRect {
        decoration.projectionRect ?? finalRect
    }

    public init(
        sourceCrop: NormalizedCrop,
        baseRect: CompositionRect,
        finalRect: CompositionRect,
        projectedQuad: ProjectedScreenQuad,
        cornerRadius: Double,
        borderWidth: Double,
        borderColor: HexColor,
        borderOpacity: Double,
        shadow: FrameShadow?,
        decoration: FrameScreenDecoration = .none,
        mosaics: [FrameMosaicScene] = [],
        opacity: Double = 1
    ) {
        self.sourceCrop = sourceCrop.clamped()
        self.baseRect = baseRect
        self.finalRect = finalRect
        self.projectedQuad = projectedQuad
        self.cornerRadius = max(cornerRadius, 0)
        self.borderWidth = max(borderWidth, 0)
        self.borderColor = borderColor
        self.borderOpacity = min(max(borderOpacity, 0), 1)
        self.shadow = shadow
        self.decoration = decoration
        self.mosaics = mosaics
        self.opacity = min(max(opacity, 0), 1)
    }
}

public struct FrameCameraScene: Equatable, Sendable {
    /// The video immediately beneath this camera inset in paint order.
    public var insetVideoID: UUID?
    /// A normally foreground camera sits just below this video, still above
    /// graphics on lower tracks. A fullscreen talking head stays on the base.
    public var coveringVideoID: UUID?
    public var rect: CompositionRect
    public var contentFill: CameraContentFillLayout?
    public var sourceFocus = NormalizedPoint(x: 0.5, y: 0.5)
    public var contentScale: Double = 1
    public var cornerRadius: Double
    public var borderWidth: Double
    public var borderColor: HexColor
    public var shadow: FrameShadow?
    public var opacity: Double
    public var isMirrored: Bool
    public var beauty: CameraBeautySettings
    public var usesCircularCorners: Bool

    public init(
        rect: CompositionRect,
        contentFill: CameraContentFillLayout?,
        cornerRadius: Double,
        borderWidth: Double,
        borderColor: HexColor = .white,
        shadow: FrameShadow?,
        opacity: Double,
        isMirrored: Bool,
        beauty: CameraBeautySettings = CameraBeautySettings(),
        usesCircularCorners: Bool = false,
        sourceFocus: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5), contentScale: Double = 1
    ) {
        self.rect = rect
        self.contentFill = contentFill
        self.sourceFocus = sourceFocus
        self.contentScale = contentScale
        self.cornerRadius = max(cornerRadius, 0)
        self.borderWidth = max(borderWidth, 0)
        self.borderColor = borderColor
        self.shadow = shadow
        self.opacity = min(max(opacity, 0), 1)
        self.isMirrored = isMirrored
        self.beauty = beauty
        self.usesCircularCorners = usesCircularCorners
    }
}

public enum FrameCursorAttachment: Equatable, Sendable {
    /// The cursor is authored in the recorded-screen coordinate space and must
    /// be transformed with that decorated layer, including future 3D motion.
    case screen
}

public struct FrameCursorScene: Equatable, Sendable {
    public var assetID: CursorAssetID
    public var metrics: CursorAssetMetrics
    /// Canonical 2D layout. In 3D only the hotspot is projected. The sprite
    /// and click feedback keep their authored size in canvas pixels.
    public var layout: CursorRenderLayout
    public var isClicking: Bool
    public var clickPhase: PointerClickPhase?
    public var clickStyle: CursorClickEffectStyle
    public var clickColor: HexColor?
    public var clickOpacity: Double
    public var clickScale: Double
    public var rotationRadians: Double
    /// Hotspot-anchored scale of the cursor bitmap only (click effects keep
    /// their own geometry). 1 means at rest.
    public var pressScale: Double
    public var shadow: FrameShadow?
    public var attachment: FrameCursorAttachment
    public var blurRadius: Double = 0
    public var blurAngle: Double = 0

    public var effectiveClickColor: HexColor {
        clickColor ?? metrics.clickColor
    }

    public init(
        assetID: CursorAssetID,
        metrics: CursorAssetMetrics,
        layout: CursorRenderLayout,
        isClicking: Bool,
        clickPhase: PointerClickPhase? = nil,
        clickStyle: CursorClickEffectStyle = .ripple,
        clickColor: HexColor? = nil,
        clickOpacity: Double = 0.8,
        clickScale: Double = 1.0,
        rotationRadians: Double = 0,
        pressScale: Double = 1,
        shadow: FrameShadow?,
        attachment: FrameCursorAttachment = .screen
    ) {
        self.assetID = assetID
        self.metrics = metrics
        self.layout = layout
        self.isClicking = isClicking
        self.clickPhase = clickPhase
        self.clickStyle = clickStyle
        self.clickColor = clickColor
        self.clickOpacity = min(max(clickOpacity, 0.05), 1.0)
        self.clickScale = min(max(clickScale, 0.4), 3.0)
        self.rotationRadians = rotationRadians.isFinite ? rotationRadians : 0
        self.pressScale = pressScale.isFinite && pressScale > 0 ? pressScale : 1
        self.shadow = shadow
        self.attachment = attachment
    }
}

public struct FrameStickerScene: Equatable, Sendable {
    public var id: UUID
    public var relativePath: String
    public var position: NormalizedPoint
    public var width: Double
    public var rotationRadians: Double
    public var opacity: Double
    public var scale: Double
    public var offset: NormalizedPoint
    public var cornerRadius: Double
    public var borderWidth: Double
    public var borderColor: HexColor
    public var shadowOpacity: Double
    public var shadowRadius: Double
    public var shadowOffset: CompositionPoint
    public var backdropBlur: Double
    public var backdropBlurIncludesCamera: Bool
    public var hidesScreen: Bool
    public var hidesCamera: Bool
    /// Entrance/exit visibility before the user's authored sticker opacity is
    /// applied. Joined background treatment lives separately in the frame
    /// backdrop so two partially visible images cannot expose the recording.
    public var transitionProgress: Double
    public var layerIndex: Int
    public var sourceTime: TimeInterval = 0
    public var shadowFollowsAlpha = false
    public var inkDesign: StickerDesign?
    public var inkProgress: Double = 1
}

public enum FrameLayerRole: String, Equatable, Sendable {
    case background
    case screen
    case cursor
    case spotlight
    case camera
    case stickers
    case animations
    case subtitles
    case videos
}

/// One overlay video at this frame (EDT-054).
public struct FrameVideoScene: Equatable, Sendable {
    public var maskShape: VideoMaskShape
    public let mediaRotation: MediaRotation?
    private let sourceAspect: Double
    public var maskCornerRadius: Double
    public var maskRadiusFraction: Double {
        switch maskShape {
        case .rectangle: 0
        case .rounded: maskCornerRadius
        case .circle: 0.5
        }
    }

    public var contentPosition: NormalizedPoint
    public var contentScale: Double
    public var id: UUID
    public var sourcePath: String
    public var sourceTime: TimeInterval
    public var position: NormalizedPoint
    public var width: Double
    public var aspect: Double
    public var opacity: Double
    public var layerIndex: Int

    public init(clip: VideoClip, at time: TimeInterval) {
        id = clip.id
        sourcePath = clip.sourcePath
        let mapped = clip.isFreezeFrame ? 0 : clip.sourceStart + max(time - clip.timing.startTime, 0) * clip.playbackRate
        // A valid half-open tail can round onto the exclusive source boundary.
        if let end = clip.sourceFileEnd, mapped >= end, mapped <= end + VideoClip.sourceTimeTolerance {
            sourceTime = end.nextDown
        } else {
            sourceTime = mapped
        }
        position = clip.position
        width = clip.width
        maskShape = clip.maskShape
        maskCornerRadius = clip.maskCornerRadius
        contentPosition = clip.contentPosition
        contentScale = clip.contentScale
        aspect = clip.maskAspect
        sourceAspect = clip.orientedAspect
        mediaRotation = clip.mediaRotation
        opacity = clip.opacity
        layerIndex = clip.layerIndex
    }

    /// A translucent video or the empty corners outside a mask can still
    /// show the camera. Only a fully covered camera bounds counts as a cut.
    func covers(_ rect: CompositionRect, on canvas: CompositionSize) -> Bool {
        guard opacity >= 1 else { return false }
        let w = width * canvas.width, h = w * aspect
        let x = position.x * canvas.width, y = position.y * canvas.height
        let radius = maskRadiusFraction * min(w, h)
        let dx = abs(rect.midX - x) + rect.width / 2 - w / 2
        let dy = abs(rect.midY - y) + rect.height / 2 - h / 2
        guard dx <= 0.000001, dy <= 0.000001 else { return false }
        return hypot(max(0, dx + radius), max(0, dy + radius)) <= radius + 0.000001
    }

    mutating func applyZoom(_ sample: ZoomSample, canvasAspect: Double) {
        guard sample.scale > 1 || sample.framingProgress > 0 else { return }
        // The focus picker shows the original media. Map that point through the user's
        // existing crop before animating the whole card, including its rounded mask.
        guard let fill = CameraContentFill.layout(sourceWidth: 1, sourceHeight: sourceAspect,
            target: .init(x: 0, y: 0, width: 1, height: aspect), focus: contentPosition,
            contentScale: contentScale, overscan: 1) else { return }
        let visible = fill.visibleSource
        let crop = NormalizedCrop(x: visible.x, y: visible.y / sourceAspect,
                                  width: visible.width, height: visible.height / sourceAspect)
        let height = width * aspect * canvasAspect
        guard width > 0, height > 0 else { return }
        let canvas = CompositionRect(x: 0.5 - position.x / width, y: 0.5 - position.y / height,
                                     width: 1 / width, height: 1 / height)
        let coversCanvas = canvas.x >= -0.000001 && canvas.y >= -0.000001
            && canvas.x + canvas.width <= 1.000001 && canvas.y + canvas.height <= 1.000001
        let oriented = mediaRotation.map { rotation in
            let originalAspect = rotation.swapsAxes ? sourceAspect : 1 / sourceAspect
            return sample.mappingFocus(MediaRotation.Transform(rotation: rotation, sourceAspect: originalAspect).forward)
        } ?? sample
        let transform = ZoomViewportTransform.make(from: oriented, crop: crop, covering: coversCanvas ? canvas : nil)
        position.x += transform.translation.x * width
        position.y += transform.translation.y * height
        width *= transform.scale
    }
}

/// The subtitle line visible at this frame, with its style (EDT-054).
public struct FrameSubtitleScene: Equatable, Sendable {
    public var cueID: UUID
    public var text: String
    public var secondaryText: String?
    public var style: SubtitleStyle
    /// Seconds since the cue began and until it ends, for entrances/exits.
    public var elapsed: TimeInterval
    public var remaining: TimeInterval
}

/// One Rive motion graphic at this frame. `localTime` is clip-local and is
/// quantised to the plan's frame grid by the renderer, never advanced freely.
public struct FrameAnimationScene: Equatable, Sendable {
    public var playbackRate: Double
    public var id: UUID
    public var sourcePath: String
    public var artboard: String?
    public var stateMachine: String?
    public var localTime: TimeInterval
    public var position: NormalizedPoint
    public var width: Double
    public var opacity: Double
    public var properties: [String: AnimationPropertyValue]
    public var layerIndex: Int
    public var elementEdits: [String: MotionElementEdit]
    public var hostsCamera = false
    /// A second framing of the already presented main picture, evaluated
    /// before any overlay. It has no media clock or audio of its own.
    public struct MainTrackInset: Equatable, Sendable {
        public var frame: FrameCameraScene
        public var aboveGraphics: Bool
    }
    public var mainTrackInset: MainTrackInset?
    /// The fixed hole and its presentation position in canvas coordinates.
    /// Both exclude the native underlay's antialiasing bleed.
    public struct MovingMatte: Equatable, Sendable {
        public var aperture, presented: CompositionRect
        public var cornerRadius, reveal: Double
    }
    public var movingMatte: MovingMatte?

    public init(clip: AnimationClip, at time: TimeInterval) {
        id = clip.id
        sourcePath = clip.sourcePath
        artboard = clip.artboard
        stateMachine = clip.stateMachine
        localTime = max(time - clip.timing.startTime, 0) * clip.playbackRate + max(clip.timeOffset, 0)
        playbackRate = clip.playbackRate
        position = clip.position
        width = clip.width
        opacity = clip.opacity
        properties = clip.properties
        layerIndex = clip.layerIndex
        elementEdits = clip.elementEdits
    }
}

/// EDT-071: an HTML motion on the main track at this frame. Its picture
/// replaces the screen source, so the screen's framing (full canvas or the
/// recording's frame style) applies to it like to any inserted video.
public struct FrameInsertedMotionScene: Equatable, Sendable {
    public var playbackRate: Double = 1
    public var sourcePath: String
    public var localTime: TimeInterval
    public var properties: [String: AnimationPropertyValue]
    public var elementEdits: [String: MotionElementEdit]

    public init(sourcePath: String, localTime: TimeInterval, properties: [String: AnimationPropertyValue],
                elementEdits: [String: MotionElementEdit] = [:], playbackRate: Double = 1) {
        self.sourcePath = sourcePath
        self.localTime = localTime
        self.properties = properties
        self.elementEdits = elementEdits
        self.playbackRate = playbackRate
    }
}

/// An original still/GIF evaluated on the inserted segment's source clock.
public struct FrameInsertedImageScene: Equatable, Sendable {
    public var sourcePath: String
    public var localTime: TimeInterval

    public init(sourcePath: String, localTime: TimeInterval) {
        self.sourcePath = sourcePath
        self.localTime = localTime
    }
}

/// Complete immutable interpretation of one project time. A renderer may read
/// media frames and this value, but must never read `RecorderProject` directly.
public struct FrameKeyboardHint: Equatable, Sendable {
    public let activity: KeyboardActivity
    public let visibility: Double
    public let typingPhase: Double
    public let style: KeyboardHintStyle
    public var opacity: Double { visibility * style.opacity }
}

public struct FrameScene: Equatable, Sendable {
    public var time: TimeInterval
    public var canvasSize: CompositionSize
    public var color: FrameColorContract
    public var background: FrameBackgroundScene
    public var screen: FrameScreenScene
    public var camera: FrameCameraScene?
    public var cursor: FrameCursorScene?
    public var keyboardHint: FrameKeyboardHint?
    public var stickers: [FrameStickerScene]
    public var stickerBackdrop: FrameStickerBackdropScene
    public var animations: [FrameAnimationScene]
    public var subtitle: FrameSubtitleScene?
    public var videos: [FrameVideoScene]
    public var layerOrder: [FrameLayerRole]
    public var cameraBeforeVisualOverlays: Bool {
        layerOrder.prefix { $0 != .animations && $0 != .videos && $0 != .stickers }.contains(.camera)
    }
    public var insertedMotion: FrameInsertedMotionScene?
    public var insertedImage: FrameInsertedImageScene?

    public init(
        time: TimeInterval,
        canvasSize: CompositionSize,
        color: FrameColorContract,
        background: FrameBackgroundScene,
        screen: FrameScreenScene,
        camera: FrameCameraScene?,
        cursor: FrameCursorScene?,
        keyboardHint: FrameKeyboardHint? = nil,
        stickers: [FrameStickerScene] = [],
        stickerBackdrop: FrameStickerBackdropScene? = nil,
        animations: [FrameAnimationScene] = [],
        subtitle: FrameSubtitleScene? = nil,
        videos: [FrameVideoScene] = [],
        layerOrder: [FrameLayerRole],
        insertedMotion: FrameInsertedMotionScene? = nil,
        insertedImage: FrameInsertedImageScene? = nil
    ) {
        self.time = time
        self.canvasSize = canvasSize
        self.color = color
        self.background = background
        self.screen = screen
        self.camera = camera
        self.cursor = cursor
        self.keyboardHint = keyboardHint
        self.stickers = stickers
        self.stickerBackdrop = stickerBackdrop ?? FrameStickerBackdropScene(stickers: stickers)
        self.animations = animations
        self.subtitle = subtitle
        self.videos = videos
        self.layerOrder = layerOrder
        self.insertedMotion = insertedMotion
        self.insertedImage = insertedImage
    }
}

/// One output-frame request. Preview and export consume one identical scene.
public struct FrameRenderPlan: Equatable, Sendable {
    public var outputDuration: TimeInterval
    public var frameRate: Int
    public var scene: FrameScene

    public init(
        outputDuration: TimeInterval,
        frameRate: Int,
        scene: FrameScene
    ) {
        self.outputDuration = outputDuration
        self.frameRate = frameRate
        self.scene = scene
    }
}

/// The only project-aware per-frame interpreter. Render backends receive the
/// resulting immutable plan and API-specific media-frame handles separately.
public enum FrameSceneEvaluator {
    /// A preview may reuse an expensive video-frame plan at 30/60 Hz, but the
    /// pointer still belongs to the display-link clock. Re-evaluate only its
    /// recorded path, visibility, shape and click phase against that plan's
    /// screen geometry; never quantize those to the cached video-frame time.
    public static func refreshingCursor(
        in plan: FrameRenderPlan,
        at presentationTime: TimeInterval,
        project: RecorderProject,
        pointerTrack: ProjectPointerTrack?,
        cursorMetrics: CursorAssetMetrics?,
        cursorMetricsByAssetID: [CursorAssetID: CursorAssetMetrics],
        zoomTrack: ZoomAnimationTrack
    ) -> FrameRenderPlan {
        let project = project.sceneProject(atOutputTime: presentationTime)
        let time = presentationTime.isFinite
            ? min(max(presentationTime, 0), plan.outputDuration) : 0
        let recordingZooms = zoomTrack.forTarget(.recording)
        let hardCutAutomaticClip = hardCutAutomaticEntry(
            activeClip: recordingZooms.activeClip(at: time),
            zoomTrack: recordingZooms
        )
        let pointer = pointerTrack?.evaluation(
            at: time,
            motion: project.motion,
            style: project.cursorStyle,
            automaticEntry: hardCutAutomaticClip
        )
        var result = plan
        if result.scene.insertedImage != nil,
           let playback = project.timeline.insertedPlayback(atOutputTime: time) {
            // Native image animation follows the media clock, independently
            // of the low-rate video stand-in and cached geometry samples.
            result.scene.insertedImage?.localTime = playback.localTime
        }
        // Keep the cached video/background phase. Advancing scene.time here
        // would also re-render a full-canvas animated wallpaper at cursor Hz.
        result.scene.cursor = result.scene.insertedImage != nil ? nil : cursorScene(
            sample: pointer?.cursor,
            project: project,
            metrics: cursorMetrics,
            metricsByAssetID: cursorMetricsByAssetID,
            frameRate: plan.frameRate,
            screen: plan.scene.screen,
            canvasSize: plan.scene.canvasSize
        )
        result.scene.layerOrder.removeAll { $0 == .cursor }
        if result.scene.cursor != nil,
           let screenIndex = result.scene.layerOrder.firstIndex(of: .screen) {
            result.scene.layerOrder.insert(.cursor, at: screenIndex + 1)
        }
        return result
    }

    private static func hardCutAutomaticEntry(
        activeClip: ZoomAnimationClip?,
        zoomTrack: ZoomAnimationTrack
    ) -> ZoomAnimationClip? {
        guard let clip = activeClip,
              clip.origin == .automatic,
              clip.enterDuration <= 0.001,
              zoomTrack.adjacentPreviousClip(to: clip) == nil else {
            return nil
        }
        return clip
    }

    public static func renderPlan(
        project: RecorderProject,
        presentationTime: TimeInterval,
        outputDuration: TimeInterval,
        frameRate: Int,
        canvasSize: CompositionSize,
        sourceAspectRatio: Double,
        cameraSourceSize: CompositionSize? = nil,
        pointerTrack: ProjectPointerTrack? = nil,
        cursorMetrics: CursorAssetMetrics? = nil,
        cursorMetricsByAssetID: [CursorAssetID: CursorAssetMetrics] = [:],
        zoomTrack: ZoomAnimationTrack? = nil,
        screenMotionTrack: ScreenMotionTrack? = nil,
        cameraMotionTrack: CameraMotionTrack? = nil,
        stickerTrack: StickerTransitionTrack? = nil,
        overlayIndex: OverlayPlaybackIndex? = nil,
        cameraTimeline: TimelineMediaPlan? = nil,
        recordingSourceID: UUID? = nil,
        recordingMatches: [UUID: NormalizedCrop] = [:],
        recordingAspects: RecordingAspectTransitions? = nil,
        geometrySourceAspectRatio: Double? = nil,
        layoutAspectRatio: Double? = nil,
        color: FrameColorContract = .sdrDesktop,
        bypassScreenEffects: Bool = false
    ) -> FrameRenderPlan {
        let safeDuration = outputDuration.isFinite ? max(outputDuration, 0) : 0
        let safeTime = presentationTime.isFinite
            ? min(max(presentationTime, 0), safeDuration)
            : 0
        let current = scene(
            project: project,
            time: safeTime,
            outputDuration: safeDuration,
            frameRate: frameRate,
            canvasSize: canvasSize,
            sourceAspectRatio: sourceAspectRatio,
            cameraSourceSize: cameraSourceSize,
            pointerTrack: pointerTrack,
            cursorMetrics: cursorMetrics,
            cursorMetricsByAssetID: cursorMetricsByAssetID,
            zoomTrack: zoomTrack,
            screenMotionTrack: screenMotionTrack,
            cameraMotionTrack: cameraMotionTrack,
            stickerTrack: stickerTrack,
            overlayIndex: overlayIndex,
            cameraTimeline: cameraTimeline,
            recordingSourceID: recordingSourceID,
            recordingMatches: recordingMatches,
            recordingAspects: recordingAspects,
            geometrySourceAspectRatio: geometrySourceAspectRatio,
            layoutAspectRatio: layoutAspectRatio,
            color: color,
            bypassScreenEffects: bypassScreenEffects
        )
        return FrameRenderPlan(
            outputDuration: safeDuration,
            frameRate: max(frameRate, 1),
            scene: current
        )
    }

    public static func scene(
        project: RecorderProject,
        time: TimeInterval,
        outputDuration: TimeInterval? = nil,
        frameRate: Int? = nil,
        canvasSize: CompositionSize,
        sourceAspectRatio: Double,
        cameraSourceSize: CompositionSize? = nil,
        pointerTrack: ProjectPointerTrack? = nil,
        pointerEvaluation: PointerTrackEvaluation? = nil,
        cursorMetrics: CursorAssetMetrics? = nil,
        cursorMetricsByAssetID: [CursorAssetID: CursorAssetMetrics] = [:],
        zoomTrack: ZoomAnimationTrack? = nil,
        screenMotionTrack: ScreenMotionTrack? = nil,
        cameraMotionTrack: CameraMotionTrack? = nil,
        stickerTrack: StickerTransitionTrack? = nil,
        overlayIndex: OverlayPlaybackIndex? = nil,
        cameraTimeline: TimelineMediaPlan? = nil,
        recordingSourceID: UUID? = nil,
        recordingMatches: [UUID: NormalizedCrop] = [:],
        recordingAspects: RecordingAspectTransitions? = nil,
        geometrySourceAspectRatio: Double? = nil,
        layoutAspectRatio: Double? = nil,
        color: FrameColorContract = .sdrDesktop,
        bypassScreenEffects: Bool = false
    ) -> FrameScene {
        let width = max(canvasSize.width, 2)
        let height = max(canvasSize.height, 2)
        // Let the media plan decide membership at fractional recording cuts,
        // including when sampling the camera on either side of a transition.
        let cameraSourceSize = cameraTimeline?.contains(outputTime: time) == false ? nil : cameraSourceSize
        let cameraAspect = cameraSourceSize.map { max($0.width, 1) / max($0.height, 1) }
        // Resolve both sides against the authored global defaults. Applying
        // the incoming override first would erase an outgoing inherited style.
        let boundary = project.timeline.recordingSegmentBoundary(atOutputTime: time)
        let sampleTime = time.isFinite ? max(time, 0) : 0
        let allZooms = zoomTrack?.bounded(to: outputDuration)
            ?? ZoomAnimationTrack(project.zoomAnimations, outputDuration: outputDuration)
        let resolvedScreenTrack = screenMotionTrack ?? ScreenMotionTrack(project.timeline.screenMotionClips)
        let recordingZooms = allZooms.forTarget(.recording)
        let settledCanvas = project.screenCanvas(atOutputTime: time, recordingSourceID: recordingSourceID,
            boundary: boundary, zooms: recordingZooms, spatial: resolvedScreenTrack)
        let settledCamera = project.settledCamera(atOutputTime: time, boundary: boundary, cameraTimeline: cameraTimeline)
        let cameraBase = cameraAspect.flatMap {
            project.cameraAppearanceTransitionSample(atOutputTime: time, cameraAspectRatio: $0,
                canvasAspectRatio: width / height, boundary: boundary, cameraTimeline: cameraTimeline)
        }
        let sourceProject = project
        var project = project
        boundary.segment?.sceneStyle?.apply(to: &project)
        project.canvas = settledCanvas
        project.camera = settledCamera
        let insertedMedia = boundary.segment?.media
        // A generated title draws into the current canvas. Neither the
        // recording nor the timing movie supplies its intrinsic dimensions.
        let isTitleScene = insertedMedia?.titleSceneID != nil && insertedMedia?.motionPath != nil
        let sourceAspectRatio = isTitleScene ? width / height : (insertedMedia?.sourceAspectRatio ?? sourceAspectRatio)
        let mediaTransform = boundary.segment?.mediaRotation?.nonIdentity.map { rotation in
            let crop = sourceProject.resolvedCrop(for: boundary.segment).clamped()
            return MediaRotation.Transform(rotation: rotation, sourceAspect: sourceAspectRatio * crop.width / crop.height)
        }
        let geometrySourceAspectRatio = (isTitleScene || insertedMedia?.imagePath != nil) ? nil : geometrySourceAspectRatio
            ?? recordingAspects?.sourceAspectRatio(atOutputTime: time, sourceID: recordingSourceID)
        if insertedMedia?.imagePath != nil, insertedMedia?.usesFrameStyle == false {
            // A flat image still uses the fitted source geometry, padding and
            // authored transform. Only recording frame chrome is omitted.
            project.canvas.cornerRadius = 0
            project.canvas.borderWidth = 0
            project.canvas.shadowStrength = 0
            project.canvas.screenFrame = .none
        }
        // The opening roster belongs to the recording that starts the output,
        // and `project.media` is about to become the current frame's source.
        let openingSourceID = project.openingRecordingSourceID
        let openingDeclaresCamera = project.openingDeclaresCamera
        let activeSource = (recordingSourceID ?? boundary.segment?.resolvedSourceID).flatMap { project.source($0) }
        if let source = activeSource {
            project.media = source.media
        }
        // Keep the editor’s two independently authored tracks separate.
        // The scene under the playhead still controls canvas, camera and cursor.
        let (recordingTrack, returning) = recordingZooms.recordingPlayback(
            at: sampleTime, boundary: boundary, project: sourceProject, spatial: resolvedScreenTrack)
        let zoomShots = recordingTrack.authoredShots(at: sampleTime)
        let spatialShot = resolvedScreenTrack.lastStartedClip(at: sampleTime)
        let currentLens = project.motion.lens
        let zoomStyle = returning.map { $0.previous.sceneStyle?.motion ?? sourceProject.motion } ?? project.motion
        let zoomMotion = zoomStyle.withShotLens(zoomShots.map {
            sourceProject.recordingLens(for: $0.current, currentScene: currentLens)
        })
        let spatialMotion = project.motion.withShotLens(spatialShot.map {
            sourceProject.recordingLens(for: $0, currentScene: currentLens)
        })
        let resolvedZoomTrack: ZoomAnimationTrack
        if let pointerTrack, zoomMotion.lens.mode != .classic {
            resolvedZoomTrack = pointerTrack.lensCache.track(
                recordingTrack, crop: returning.map { sourceProject.resolvedCrop(for: $0.previous) }
                    ?? project.canvas.crop.clamped(), pointer: pointerTrack,
                project: sourceProject, spatial: resolvedScreenTrack)
        } else {
            resolvedZoomTrack = recordingTrack
        }
        let resolvedStickerTrack = stickerTrack ?? StickerTransitionTrack(project.timeline.stickerClips)
        let suppressesFirstStickerEntry = project.openingSequence.isEnabled
            && !project.openingSequence.preset.isEditorial
            && project.openingSequence.includedElements.contains(.stickers)
        let junction = resolvedScreenTrack.junction(at: sampleTime, zooms: resolvedZoomTrack)
        let transferring = junction?.isBlending(at: sampleTime) == true
        let activeZoomClip = transferring ? junction?.zoom
            : junction?.entering3D == true ? nil : resolvedZoomTrack.activeClip(at: sampleTime)
        let activeAutomaticClip = activeZoomClip.flatMap {
            $0.origin == .automatic ? $0 : nil
        }
        let reanchorsAtCut = activeAutomaticClip.map {
            pointerTrack?.automaticEntryStartsAfterCut($0) ?? false
        } ?? false
        let hardCutAutomaticClip = hardCutAutomaticEntry(
            activeClip: activeAutomaticClip,
            zoomTrack: resolvedZoomTrack
        )
        let suppressesBridgeForHardCut = hardCutAutomaticClip.map {
            pointerTrack?.automaticEntryStartsAfterCut($0) ?? false
        } ?? false
        let pointer = (suppressesBridgeForHardCut ? nil : pointerEvaluation) ?? pointerTrack?.evaluation(
            at: sampleTime,
            motion: project.motion,
            style: project.cursorStyle,
            automaticEntry: hardCutAutomaticClip
        ) ?? PointerTrackEvaluation(position: nil, cursor: nil)
        let automaticCamera = activeAutomaticClip.map { clip in
            pointerTrack?.automaticCameraPose(
                at: sampleTime, clip: clip, motion: zoomMotion, crop: project.canvas.crop
            ) ?? LensPose(focus: clip.focus)
        }
        let inheritedAutomaticCameraPosition: NormalizedPoint? = activeZoomClip
            .flatMap { resolvedZoomTrack.adjacentPreviousClip(to: $0) }
            .flatMap { previous in
                guard previous.origin == .automatic else { return nil }
                return pointerTrack?.automaticCameraFocus(
                    at: max(previous.startTime, previous.endTime.nextDown),
                    clip: previous,
                    motion: project.motion.withShotLens(sourceProject.recordingLens(for: previous)), crop: project.canvas.crop
                ) ?? previous.focus
            }
        let activeScreenMotionClip = transferring ? junction?.spatial
            : junction?.entering3D == false ? nil : resolvedScreenTrack.activeClip(at: sampleTime)
        let trackingSpan = activeScreenMotionClip.map { resolvedScreenTrack.trackingSpan(for: $0, project: sourceProject) }
        let screenPose: LensPose? = trackingSpan.flatMap { clip in
            guard clip.origin == .automatic else { return nil }
            return pointerTrack?.automaticScreenPose(at: sampleTime, clip: clip, motion: spatialMotion,
                crop: project.canvas.crop, mediaTransform: mediaTransform)
                ?? LensPose(focus: clip.followReference ?? clip.target.position)
        }
        let previousSpatial = activeScreenMotionClip.flatMap { resolvedScreenTrack.adjacentPreviousClip(to: $0) }
        let sharedTracking = screenPose?.opticalFocus != nil &&
            trackingSpan?.timing.startTime != activeScreenMotionClip?.timing.startTime
        let inheritedAutomaticScreenMotionFocus: NormalizedPoint? = previousSpatial.flatMap { previous in
            guard previous.origin == .automatic else { return nil }
            if sharedTracking, let screenPose { return screenPose.focus }
            let span = resolvedScreenTrack.trackingSpan(for: previous, project: sourceProject)
            return pointerTrack?.automaticScreenPose(
                at: max(previous.timing.startTime, previous.timing.endTime.nextDown),
                clip: span, motion: project.motion.withShotLens(sourceProject.recordingLens(for: previous)),
                crop: project.canvas.crop, mediaTransform: mediaTransform
            ).focus ?? previous.followReference ?? previous.target.position
        }
        let styleScale = CompositionSceneEvaluator.canonicalStyleScale(
            canvasWidth: width,
            canvasHeight: height
        )
        let handoff = activeScreenMotionClip == nil ? RecordingHandoff(at: sampleTime, boundary: boundary,
            project: sourceProject, clip: activeZoomClip, track: resolvedZoomTrack, motion: zoomMotion,
            spatial: resolvedScreenTrack, matches: recordingMatches) : nil
        var geometry = CompositionSceneEvaluator.evaluate(
            project: project,
            time: sampleTime,
            canvasWidth: width,
            canvasHeight: height,
            sourceAspectRatio: geometrySourceAspectRatio ?? sourceAspectRatio,
            layoutAspectRatio: layoutAspectRatio,
            cameraAspectRatio: cameraAspect,
            styleScale: styleScale,
            automaticZoomFocus: automaticCamera?.focus,
            inheritedAutomaticZoomFocus: inheritedAutomaticCameraPosition,
            reanchorAutomaticEntry: reanchorsAtCut,
            automaticScreenMotionFocus: screenPose?.focus,
            inheritedAutomaticScreenMotionFocus: inheritedAutomaticScreenMotionFocus,
            zoomTrack: resolvedZoomTrack,
            screenMotionTrack: resolvedScreenTrack,
            cameraMotionTrack: cameraMotionTrack,
            cameraMotionBase: cameraBase, zoomMotion: zoomMotion, spatialMotion: spatialMotion,
            matchedRegion: handoff?.region, mediaTransform: mediaTransform
        )
        returning?.apply(to: &geometry.screen, project: sourceProject, zooms: resolvedZoomTrack,
            motion: zoomMotion, spatial: resolvedScreenTrack, pointer: pointerTrack, aspects: recordingAspects,
            sourceAspect: sourceAspectRatio, layoutAspect: layoutAspectRatio,
            size: canvasSize, styleScale: styleScale)
        // The opening roster must remain stable for its whole duration. Using
        // the current frame's active clips made every earlier element change
        // delay and duration when a sticker or camera appeared mid-opening.
        let hasOpeningSticker = resolvedStickerTrack.hasOpeningSticker
        // A camera size measured on another recording's segment says nothing
        // about the opening, so it only counts for the opening's own source.
        let hasOpeningCamera = (openingDeclaresCamera
            || (cameraSourceSize != nil && openingSourceID == (recordingSourceID ?? RecordingSource.primaryID)))
            && !project.camera.isHidden
        let availableOpeningElements = project.openingSequence.participatingElements(
            hasCamera: hasOpeningCamera, hasOpeningSticker: hasOpeningSticker
        )
        var screenOpening = openingSample(
            for: .screen,
            sequence: project.openingSequence,
            activeElements: availableOpeningElements,
            at: sampleTime,
            canvasWidth: width,
            canvasHeight: height
        )
        var screenGeometry = geometry.screen
        // A programme opening owns the first entrance. Never play the tail
        // of a second, hidden entrance once the opening finishes.
        if let clip = activeScreenMotionClip, let direction = clip.entrance,
           !((project.openingSequence.preset.isEditorial || availableOpeningElements.contains(.screen))
                && project.openingSequence.isEnabled
                && clip.timing.startTime < project.openingSequence.duration) {
            let timing = clip.timing
            let duration = min(timing.duration, timing.leadInDuration)
            let elapsed = sampleTime - timing.startTime
            if duration > 0, elapsed >= 0, elapsed < duration {
                let phase = timing.leadInProgressOffset
                    + (1 - timing.leadInProgressOffset) * elapsed / duration
                let eased = timing.easing == .spring ? RecordingLens.ease.value(at: phase)
                    : ZoomInterpolator.easedProgress(phase, preset: timing.easing,
                        customCurve: timing.customCurve, motion: project.motion)
                screenOpening = flight(direction, progress: eased, width: width, height: height,
                    rect: screenGeometry.finalRect)
            }
        }
        let zoom = screenGeometry.zoom
        screenGeometry.finalRect = openingRect(
            screenGeometry.finalRect,
            sample: screenOpening
        )
        screenGeometry.finalCornerRadius *= screenOpening.scale
        screenGeometry.finalBorderWidth *= screenOpening.scale
        let screenShadow: FrameShadow? = project.canvas.shadowStrength > 0
            ? FrameShadow(
                opacity: project.canvas.shadowStrength,
                radius: 22 * styleScale * screenGeometry.manualScale
                    * screenGeometry.viewport.scale * screenOpening.scale,
                offset: CompositionPoint(
                    x: 0,
                    y: 12 * styleScale * screenGeometry.manualScale
                        * screenGeometry.viewport.scale * screenOpening.scale
                )
            )
            : nil
        let decoration = screenDecoration(
            style: project.canvas.screenFrame,
            frameScale: project.canvas.screenFrameScale,
            toolbarScale: project.canvas.screenFrameToolbarScale,
            outerCornerRadius: project.canvas.screenFrameOuterCornerRadius,
            contentCornerRadius: project.canvas.screenFrameContentCornerRadius,
            title: project.canvas.screenFrameTitle,
            browserAddress: project.canvas.screenFrameBrowserAddress,
            geometry: screenGeometry,
            styleScale: styleScale,
            groupScale: screenOpening.scale
        )
        let projectionRect = decoration.projectionRect ?? screenGeometry.finalRect
        // The inspector point addresses recorded content. The complete chrome,
        // border and shadow share its projection, but asymmetric decoration
        // must never reinterpret 0/0 as the outer toolbar corner.
        let projectedQuad = screenGeometry.projectedQuad(in: projectionRect,
            extraPitch: screenOpening.rotationX, extraYaw: screenOpening.rotationY,
            extraPerspective: screenOpening.perspective)
        let activeMosaics: [FrameMosaicScene] = project.timeline.mosaicClips.compactMap { clip in
            guard clip.timing.contains(sampleTime) else { return nil }
            return FrameMosaicScene(
                sourceRect: clip.sourceRect,
                cornerRadius: clip.cornerRadius,
                style: clip.style,
                intensity: clip.intensity,
                spotlightDimming: clip.spotlightDimming,
                transitionProgress: overlayEffectProgress(
                    timing: clip.timing,
                    style: clip.transitionStyle,
                    enterDuration: clip.transitionInDuration,
                    exitDuration: clip.transitionOutDuration,
                    at: sampleTime
                )
            )
        }
        var screen = FrameScreenScene(
            sourceCrop: project.canvas.crop,
            baseRect: screenGeometry.baseRect,
            finalRect: screenGeometry.finalRect,
            projectedQuad: projectedQuad,
            cornerRadius: screenGeometry.finalCornerRadius,
            borderWidth: screenGeometry.finalBorderWidth,
            borderColor: project.canvas.borderColor,
            borderOpacity: project.canvas.insetOpacity,
            shadow: screenShadow,
            decoration: decoration,
            mosaics: activeMosaics,
            opacity: screenOpening.opacity
        )
        screen.mediaTransform = mediaTransform
        screen.projectionAnchor = screenGeometry.projectionAnchor
        screen.zoomFocus = geometry.screen.zoom.focus
        let sequence = project.openingSequence
        if sequence.isEnabled, sequence.preset.isEditorial, sampleTime < sequence.duration {
            // Use a retained click, never the current mouse position. The focus
            // must stay put while the viewport pulls back.
            var target = NormalizedPoint(x: 0.5, y: 0.5)
            if let click = pointerTrack?.openingFocus() {
                let local = screen.contentPoint(forSource: click)
                let x = local.x, y = local.y
                if (0...1).contains(x), (0...1).contains(y) {
                    target = .init(x: (screen.baseRect.x + screen.baseRect.width * x) / width,
                                   y: (screen.baseRect.y + screen.baseRect.height * y) / height)
                }
            }
            screen.opening = FrameOpening(sequence: sequence, time: sampleTime, focus: target)
        }
        screen.focusBlur = screenOpening.defocus * styleScale
        screen.motionBlur = screenOpening.streak
        let optics = screenGeometry.optics
        let zoomWeight = zoom.framingProgress
        let lensWeight = optics.handingOff ? 1 : max(zoomWeight, optics.strength)
        let shot: ShotOptics = {
            let flat = zoomShots.map {
                ShotOptics.zoom($0.current, previous: $0.previous, camera: activeZoomClip,
                    at: sampleTime, project: sourceProject, motion: zoomMotion, scene: currentLens, sample: zoom)
            } ?? ShotOptics(zoomMotion.lens)
            guard optics.strength > 0, let shot = spatialShot else { return flat }
            let spatial = ShotOptics.spatial(shot, previous: previousSpatial, at: sampleTime,
                                             project: sourceProject, motion: spatialMotion, scene: currentLens)
            guard zoomWeight > 0 else { return spatial }
            let flatOnTop = (zoomShots?.current.startTime ?? -1) > shot.timing.startTime
            return flat.blending(to: spatial, progress: flatOnTop ? 1 - zoomWeight : optics.strength)
        }()
        let lens = shot.screenLook(scene: project.motion.lens, shotWeight: lensWeight,
            clips: project.timeline.screenEffectClips, at: sampleTime, duration: outputDuration ?? .infinity,
            bypass: bypassScreenEffects)
        if lens.texture.style != .none && lens.texture.strength > 0 {
            screen.texture = lens.texture.style
            if screen.texture == .crt { screen.scanlineStrength = lens.texture.scanlineStrength }
            screen.textureAmount = lens.texture.strength
        }
        if lens.depth > 0 || lens.blur > 0 || lens.vignette > 0 || screen.texture != .none {
            // Resolve both tracks on the cropped plane. When a zoom hands off
            // to 3D, move the focal plane continuously and expose only once.
            let optical = screen.contentPoint(forSource: automaticCamera?.opticalFocus ?? zoom.focus)
            let zoomPoint = SIMD2(optical.x, optical.y)
            let pivot = screenPose?.opticalFocus ?? screenGeometry.projectionAnchor
            let planePoint = SIMD2(pivot.x, pivot.y)
            let total = optics.strength + zoomWeight
            let center = SIMD2<Double>(repeating: 0.5)
            let shotPoint = total > 0 ? zoomPoint + (planePoint - zoomPoint) * (optics.strength / total) : center
            // A look that remains visible outside a shot needs a continuous
            // optical centre, even if the first sampled zoom is off-axis.
            let continuous = project.motion.lens.effectScope == .whole ||
                project.timeline.screenEffectClips.contains { !$0.components.isEmpty && $0.timing.contains(sampleTime) }
            let point = continuous ? center + (shotPoint - center) * min(1, lensWeight) : shotPoint
            let anchor = CompositionPoint(
                x: screen.finalRect.x + screen.finalRect.width * point.x,
                y: screen.finalRect.y + screen.finalRect.height * point.y)
            let mapper = projectedQuad.projector(from: projectionRect)
            screen.lensCenter = mapper?.project(anchor)
            // Keep the last pointer position when its glyph hides on idle.
            // Manual 3D controls the screen pose, not the depth-of-field target.
            let hotspot = pointer.cursor?.location ?? pointer.position
            let target = hotspot.flatMap(screen.pointerOnScreenPlane) ?? anchor
            let focus = handoff?.focus(at: sampleTime, target: target, screen: screen,
                project: sourceProject, pointer: pointerTrack, aspects: recordingAspects, sourceAspect: sourceAspectRatio) ?? target
            screen.focalPoint = mapper?.project(focus) ?? screen.lensCenter
            screen.vignette = lens.vignette
            if lens.depth > 0, let center = screen.focalPoint {
                // Project the automatic band before mixing it with a manual
                // canvas angle, including through a change of shot direction.
                let pitch = abs(screenGeometry.rotationX + screenOpening.rotationX)
                let yaw = abs(screenGeometry.rotationY + screenOpening.rotationY)
                let degrees = (18 * 18 + 72 * yaw) / (18 + pitch + yaw)
                let angle = -degrees * .pi / 180
                let along = CompositionPoint(x: focus.x + 16 * cos(angle), y: focus.y + 16 * sin(angle))
                let automatic = mapper?.project(along).map { atan2($0.y - center.y, $0.x - center.x) } ?? angle
                screen.focusBandAngle = lens.focusAngle(automatic: automatic)
                screen.fieldBlur = 15 * styleScale * lens.depth
            }
        }
        if lens.blur > 0 && lensWeight > 0 {
            let dt = 1.0 / 120
            if let clip = activeScreenMotionClip, optics.strength > 0 || transferring {
                // Sample geometry only. Never decode another frame or accumulate
                // playback history. Clamp to this shot so cuts cannot smear.
                func neighbor(_ t: Double) -> ScreenSceneEvaluation {
                    let time: Double
                    if let junction, transferring {
                        time = min(max(t, junction.start), junction.start + junction.duration)
                    } else {
                        time = min(max(t, clip.timing.startTime), clip.timing.effectEndTime)
                    }
                    let auto = activeAutomaticClip.flatMap {
                        pointerTrack?.automaticCameraPose(at: time, clip: $0, motion: zoomMotion, crop: project.canvas.crop)
                    }
                    let pose = clip.origin == .automatic ? pointerTrack?.automaticScreenPose(
                        at: time, clip: trackingSpan ?? clip, motion: spatialMotion, crop: project.canvas.crop) : nil
                    return CompositionSceneEvaluator.evaluate(
                        project: project, time: time, canvasWidth: width, canvasHeight: height,
                        sourceAspectRatio: geometrySourceAspectRatio ?? sourceAspectRatio, layoutAspectRatio: layoutAspectRatio,
                        styleScale: styleScale, automaticZoomFocus: auto?.focus ?? automaticCamera?.focus,
                        inheritedAutomaticZoomFocus: inheritedAutomaticCameraPosition, reanchorAutomaticEntry: reanchorsAtCut,
                        automaticScreenMotionFocus: pose?.focus ?? screenPose?.focus,
                        inheritedAutomaticScreenMotionFocus: sharedTracking ? pose?.focus : inheritedAutomaticScreenMotionFocus,
                        zoomTrack: resolvedZoomTrack, screenMotionTrack: resolvedScreenTrack,
                        zoomMotion: zoomMotion, spatialMotion: spatialMotion, mediaTransform: mediaTransform).screen
                }
                screen.exposure = ScreenExposure(previous: neighbor(sampleTime - dt), current: geometry.screen,
                    next: neighbor(sampleTime + dt), width: width, height: height, strength: lens.blur)
            } else if zoomWeight > 0 {
                let exposure = lens.blur / 0.4
                let velocity = (automaticCamera?.velocity ?? .zero) * zoomWeight
                let streak = velocity * SIMD2(screen.finalRect.width, screen.finalRect.height) / 160
                let cap = 7 * styleScale
                screen.motionBlur.x += min(cap, max(-cap, streak.x)) * exposure
                screen.motionBlur.y += min(cap, max(-cap, streak.y)) * exposure
                let before = resolvedZoomTrack.sample(at: sampleTime - dt, motion: zoomMotion)
                let after = resolvedZoomTrack.sample(at: sampleTime + dt, motion: zoomMotion)
                screen.zoomBlur = min(5, abs(after.scale - before.scale) * 135) * exposure
            }
        }
        if returning != nil || abs((geometrySourceAspectRatio ?? sourceAspectRatio) - sourceAspectRatio) > 0.000_001 {
            let crop = project.canvas.crop.clamped()
            screen.contentAspectRatio = mediaTransform?.outputAspect ?? sourceAspectRatio * crop.width / crop.height
        }
        let rate = max(1, frameRate ?? project.exportSettings.frameRate.rawValue)
        let hostTime = cameraAspect == nil ? sampleTime : sourceProject.cameraHostSampleTime(
            at: sampleTime, boundary: boundary, frameRate: rate, cameraTimeline: cameraTimeline)
        func animationTime(_ clip: AnimationClip) -> TimeInterval {
            clip.cameraSlot?.usesRecordingCamera == true ? hostTime : sampleTime
        }
        // Indices are optional for export, paused authoring and older callers.
        // Reject a stale snapshot even if an edit kept the same clip count.
        let lookup = overlayIndex?.matches(project.timeline) == true ? overlayIndex : nil
        let activeAnimations = (lookup?.candidateAnimations(sampleTime, host: hostTime) ?? project.timeline.animationClips)
            .filter { $0.opacity > 0 && $0.timing.contains(animationTime($0)) }
            .sorted(by: MotionCameraSlot.layerOrder)
        var animations = activeAnimations.map { clip in
            var frame = FrameAnimationScene(clip: clip, at: animationTime(clip))
            if insertedMedia?.isImportedVideo == true,
               let slot = clip.cameraSlot, slot.source == .mainTrack, slot.isValid {
                let rect = slot.rect(in: canvasSize, clip: clip)
                let inset = FrameCameraScene(
                    rect: rect, contentFill: nil,
                    cornerRadius: slot.radius * min(rect.width, rect.height),
                    borderWidth: slot.aboveGraphics ? 2 * styleScale : 0,
                    shadow: nil, opacity: 1, isMirrored: false,
                    usesCircularCorners: !slot.aboveGraphics,
                    sourceFocus: slot.contentPosition ?? .init(x: 0.5, y: 0.5),
                    contentScale: slot.contentScale ?? 1
                )
                frame.mainTrackInset = .init(frame: inset, aboveGraphics: slot.aboveGraphics)
            }
            return frame
        }
        let cameraOnly = insertedMedia == nil && (activeSource?.capture.source ?? project.capture.source) == .cameraOnly
        // A camera-only take has no screen plane. Resolve the primary
        // plane once here for scrubbing, playback and both export paths.
        let cameraIsFullscreen = geometry.camera.map {
            abs($0.rect.x) < 0.001 && abs($0.rect.y) < 0.001
                && abs($0.rect.width - width) < 0.001 && abs($0.rect.height - height) < 0.001
        } ?? false
        func controlsCamera(_ clip: VideoClip) -> Bool {
            clip.opacity > 0 && (clip.cameraMode == .hidden || clip.requestsCameraInset(
                cameraOnlyFullscreen: cameraOnly && cameraIsFullscreen, canvasAspect: width / height))
        }
        func videoTime(_ clip: VideoClip) -> TimeInterval {
            hostTime != sampleTime && controlsCamera(clip) ? hostTime : sampleTime
        }
        let activeVideos = (lookup?.candidateVideos(sampleTime, host: hostTime) ?? project.timeline.videoClips)
            .filter { project.timeline.presentsVideo($0, at: videoTime($0)) }
            .sorted(by: VideoClip.layerOrder)
        let host = MotionCameraSlot.Host.visible(video: activeVideos.last(where: controlsCamera),
            motion: activeAnimations.last { $0.cameraSlot?.usesRecordingCamera == true })
        let cameraHost: AnimationClip?
        let insetVideo: VideoClip?
        switch host {
        case let .motion(clip): cameraHost = clip; insetVideo = nil
        case let .video(clip): cameraHost = nil; insetVideo = clip.cameraMode == .hidden ? nil : clip
        case nil: cameraHost = nil; insetVideo = nil
        }
        let nativeCameraIsBackground = cameraOnly && cameraIsFullscreen
        let coveringVideo = host == nil && !nativeCameraIsBackground
            ? activeVideos.first { $0.cameraMode == .videoInFront } : nil
        let camera = geometry.camera.map { native in
            let base = MotionCameraSlot.Placement(rect: native.rect, radius: native.cornerRadius,
                contentPosition: settledCamera.contentPosition, contentScale: settledCamera.contentScale,
                borderWidth: native.borderWidth)
            let placement: MotionCameraSlot.Placement
            if let host, !host.hidesCamera, let cameraAspect {
                let videos = project.timeline.videoClips.filter(controlsCamera).sorted(by: VideoClip.layerOrder)
                let slots = project.timeline.animationClips.filter { $0.cameraSlot?.usesRecordingCamera == true && $0.opacity > 0 }
                    .sorted(by: MotionCameraSlot.layerOrder)
                func cameraVisible(at edge: Double, owner: MotionCameraSlot.Host?, target: MotionCameraSlot.Placement) -> Bool {
                    guard edge >= 0, edge < (outputDuration ?? .infinity) else { return false }
                    let cut = sourceProject.timeline.recordingSegmentBoundary(atOutputTime: edge)
                    if case .edited = sourceProject.timeline.sourceSequence, cut.segment == nil { return false }
                    guard sourceProject.hasVisibleCamera(in: cut.segment, at: edge, cameraTimeline: cameraTimeline)
                    else { return false }
                    let edgeMotion = cut.segment?.sceneStyle?.motion ?? sourceProject.motion
                    if !project.timeline.cameraMotionClips.isEmpty {
                        let track = cameraMotionTrack ?? CameraMotionTrack(project.timeline.cameraMotionClips)
                        let style = cut.segment?.sceneStyle?.camera ?? sourceProject.camera
                        let sample = track.sample(at: edge, base: CameraMotionState(base: style),
                            cameraAspectRatio: cameraAspect, canvasAspectRatio: width / height, motion: edgeMotion)
                        if sample.opacity <= 0 { return false }
                    }
                    if !project.timeline.stickerClips.isEmpty,
                       resolvedStickerTrack.sample(at: edge, suppressesInitialEntry: suppressesFirstStickerEntry)
                            .backdrop.cameraSuppression >= 0.999 { return false }
                    let ordered = project.timeline.videoClips.filter { project.timeline.presentsVideo($0, at: edge) }
                        .sorted(by: VideoClip.layerOrder)
                    let inFront: ArraySlice<VideoClip>
                    switch owner {
                    case let .motion(clip):
                        inFront = ordered.drop { $0.layerIndex <= clip.layerIndex }
                    case let .video(clip):
                        inFront = ordered.drop { !VideoClip.layerOrder(clip, $0) }
                    case nil:
                        let id = cut.segment?.resolvedSourceID ?? RecordingSource.primaryID
                        let source = sourceProject.source(id)?.capture.source ?? sourceProject.capture.source
                        if source == .cameraOnly && target.rect.width >= width && target.rect.height >= height {
                            inFront = ordered[...]
                        } else {
                            inFront = ordered.drop { $0.cameraMode != .videoInFront }
                        }
                    }
                    return !inFront.contains { clip in
                        var frame = FrameVideoScene(clip: clip, at: edge)
                        if clip.id == ordered.last?.id {
                            frame.applyZoom(allZooms.forTarget(.overlayVideo).sample(at: edge, motion: edgeMotion),
                                            canvasAspect: width / height)
                        }
                        return frame.covers(target.rect, on: canvasSize)
                    }
                }
                placement = MotionCameraSlot.placement(at: hostTime, frameRate: rate, host: host, videos: videos, slots: slots,
                    videoStart: project.timeline.videoPresentationStart, native: base, cameraVisible: cameraVisible) { owner in
                    var pose = base
                    switch owner {
                    case let .motion(clip):
                        guard let slot = clip.cameraSlot else { return base }
                        pose.rect = slot.rect(in: .init(width: width, height: height), clip: clip)
                        pose.radius = slot.radius * min(pose.rect.width, pose.rect.height)
                        pose.contentPosition = slot.contentPosition ?? base.contentPosition
                        pose.contentScale = slot.contentScale ?? base.contentScale
                    case .video:
                        // During a base fullscreen-to-shape cut the native rect
                        // still includes a fullscreen blend. Keep the inset shaped
                        // on both sides of that cut.
                        guard settledCamera.isFullscreen || cameraBase != nil else { return base }
                        var state = CameraMotionState(base: settledCamera)
                        state.layout = .shape(settledCamera.shape)
                        let track = cameraMotionTrack ?? CameraMotionTrack(project.timeline.cameraMotionClips)
                        let insetBase = sourceProject.cameraAppearanceTransitionSample(atOutputTime: sampleTime,
                            cameraAspectRatio: cameraAspect, canvasAspectRatio: width / height, boundary: boundary, cameraTimeline: cameraTimeline, asInset: true)
                        let sample = track.sample(at: sampleTime, base: state, cameraAspectRatio: cameraAspect,
                            canvasAspectRatio: width / height, motion: project.motion, baseSample: insetBase)
                        let target = CompositionSceneEvaluator.evaluateCamera(style: settledCamera, motion: sample,
                            screenZoomScale: geometry.screen.zoom.scale, canvasWidth: width, canvasHeight: height, styleScale: styleScale)
                        pose.rect = target.rect
                        pose.radius = target.cornerRadius
                        pose.borderWidth = target.borderWidth
                    }
                    return pose
                }
            } else {
                placement = base
            }
            let opening = openingSample(
                for: .camera,
                sequence: project.openingSequence,
                activeElements: availableOpeningElements,
                at: sampleTime,
                canvasWidth: width,
                canvasHeight: height
            )
            let openingCameraRect = openingRect(placement.rect, sample: opening)
            if let cameraHost, let slot = cameraHost.cameraSlot,
               let index = animations.lastIndex(where: { $0.id == cameraHost.id }) {
                animations[index].hostsCamera = true
                if placement.cameraReveal > 0 {
                    animations[index].movingMatte = .init(
                        aperture: slot.rect(in: .init(width: width, height: height), clip: cameraHost),
                        presented: openingCameraRect,
                        cornerRadius: placement.radius * opening.scale,
                        reveal: placement.cameraReveal)
                }
            }
            let visualFocus = placement.contentPosition
            let mirrored = settledCamera.isMirrored
            let sourceFocus = NormalizedPoint(x: mirrored ? 1 - visualFocus.x : visualFocus.x,
                                              y: visualFocus.y)
            var frame = FrameCameraScene(
                rect: openingCameraRect,
                contentFill: cameraSourceSize.flatMap {
                    CameraContentFill.layout(sourceWidth: $0.width, sourceHeight: $0.height,
                                             target: openingCameraRect, focus: sourceFocus, contentScale: placement.contentScale)
                },
                cornerRadius: placement.radius * opening.scale,
                borderWidth: placement.borderWidth * opening.scale,
                shadow: project.camera.shadowStrength > 0
                    ? FrameShadow(
                        opacity: project.camera.shadowStrength,
                        radius: 14 * styleScale,
                        offset: CompositionPoint(x: 0, y: 8 * styleScale)
                    )
                    : nil,
                opacity: project.camera.isHidden || host?.hidesCamera == true ? 0 : native.opacity * opening.opacity,
                isMirrored: mirrored,
                beauty: project.camera.beauty,
                usesCircularCorners: cameraHost?.cameraSlot?.aboveGraphics == false,
                sourceFocus: sourceFocus, contentScale: placement.contentScale
            )
            frame.insetVideoID = insetVideo?.id
            frame.coveringVideoID = coveringVideo?.id
            return frame
        }
        let cursor = cursorScene(
            sample: pointer.cursor,
            project: project,
            metrics: cursorMetrics,
            metricsByAssetID: cursorMetricsByAssetID,
            frameRate: rate,
            screen: screen,
            canvasSize: CompositionSize(width: width, height: height)
        )
        let stickerSample = stickerScenes(
            resolvedStickerTrack, at: sampleTime, suppressesInitialEntry: suppressesFirstStickerEntry
        )
        var stickers = stickerSample.stickers
        let stickerOpening = openingSample(
            for: .stickers,
            sequence: project.openingSequence,
            activeElements: availableOpeningElements,
            at: sampleTime,
            canvasWidth: width,
            canvasHeight: height
        )
        stickers = stickers.map { scene in
            var result = scene
            result.offset = NormalizedPoint(
                x: scene.offset.x + stickerOpening.offset.x / width,
                y: scene.offset.y + stickerOpening.offset.y / height
            )
            result.scale *= stickerOpening.scale
            // The authored position of a pointer is its click target. Resolve
            // the body centre only after applying all scale and rotation.
            if scene.inkDesign?.inkKind == .pointer {
                let tip = StickerInk.pointerTip
                let w = result.width * result.scale, a = result.rotationRadians
                result.offset.x -= (tip.x * cos(a) - tip.y * sin(a)) * w
                result.offset.y -= (tip.x * sin(a) + tip.y * cos(a)) * w * width / height
            }
            result.opacity *= stickerOpening.opacity
            return result
        }
        let cameraBehindOverlays = cameraHost?.cameraSlot.map { !$0.aboveGraphics }
            ?? (coveringVideo != nil || (insetVideo == nil && nativeCameraIsBackground))
        var order: [FrameLayerRole] = cameraOnly ? [.background] : [.background, .screen]
        if cameraBehindOverlays, let camera, camera.opacity > 0 { order.append(.camera) }
        if cursor != nil { order.append(.cursor) }
        // Spotlight is one dimming effect above the complete base picture,
        // not separate treatments for the wallpaper and screen texture.
        if activeMosaics.contains(where: { $0.style == .spotlight }) {
            order.append(.spotlight)
        }
        var videos = activeVideos.map { FrameVideoScene(clip: $0, at: videoTime($0)) }
        if !videos.isEmpty {
            let zoom = allZooms.forTarget(.overlayVideo).sample(at: sampleTime, motion: project.motion)
            videos[videos.count - 1].applyZoom(zoom, canvasAspect: width / height)
        }
        if !videos.isEmpty { order.append(.videos) }
        if !stickers.isEmpty { order.append(.stickers) }
        if !animations.isEmpty { order.append(.animations) }
        if !cameraBehindOverlays, let camera, camera.opacity > 0 { order.append(.camera) }
        let subtitle: FrameSubtitleScene? = {
            let cues = project.timeline.subtitleCues
            guard !cues.isEmpty else { return nil }
            let cueTime = SubtitleCue.lookupTime(at: sampleTime)
            let matched: SubtitleCue?
            if project.timeline.subtitleCuesAreSorted {
                // O(log N) binary search with zero linear fallback on silent gap frames.
                var lo = 0, hi = cues.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if cues[mid].timing.endTime <= cueTime {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                if lo < cues.count, cues[lo].timing.contains(cueTime), !cues[lo].text.isEmpty {
                    matched = cues[lo]
                } else if lo > 0, cues[lo - 1].timing.contains(cueTime), !cues[lo - 1].text.isEmpty {
                    matched = cues[lo - 1]
                } else {
                    matched = nil
                }
            } else {
                let overlapping = lookup?.overlappingCues(at: cueTime) ?? cues
                matched = overlapping.first { $0.timing.contains(cueTime) && !$0.text.isEmpty }
            }
            return matched.map {
                let style = $0.styleOverride ?? project.timeline.subtitleStyle
                return FrameSubtitleScene(
                    cueID: $0.id,
                    text: $0.text,
                    secondaryText: style.showsSecondary ? $0.secondaryText : nil,
                    style: style,
                    elapsed: max(sampleTime - $0.timing.startTime, 0),
                    remaining: max($0.timing.endTime - sampleTime, 0)
                )
            }
        }()
        if subtitle != nil { order.append(.subtitles) }
        // EDT-054: inside a main-track inserted video the recording's camera,
        // cursor and regions do not apply. An explicitly scoped preset may
        // supply this occurrence's own crop without borrowing the recording's.
        let playback = boundary.insertedPlayback(at: sampleTime)
        let inserted = playback?.media
        let insertedNow = inserted != nil
        var presentedScreen = screen
        if cameraOnly { presentedScreen.opacity = 0 }
        if let inserted {
            presentedScreen.sourceCrop = sourceProject.resolvedCrop(for: boundary.segment)
            presentedScreen.mosaics = []
            presentedScreen.fillsFrame = inserted.imagePath == nil
            // EDT-067: by default a main-track insert (title card, black)
            // covers the whole canvas with no frame styling.
            if !inserted.usesFrameStyle, inserted.imagePath == nil {
                // Start with the same cover framing as legacy full-canvas
                // inserts, then transform the actual source rectangle. Scaling
                // down can reveal the whole image instead of a cropped tile.
                let aspect = mediaTransform?.outputAspect ?? max(sourceAspectRatio * presentedScreen.sourceCrop.width
                    / max(presentedScreen.sourceCrop.height, 0.001), 0.001)
                let scale = min(max(project.canvas.contentScale, 0.25), 4)
                // A quarter turn changes the long edge. Fit the new orientation
                // rather than trimming a portrait to the middle of a landscape.
                let fitted = mediaTransform?.swapsAxes == true ? min(width, height * aspect) : max(width, height * aspect)
                let imageWidth = fitted * scale
                let imageHeight = imageWidth / aspect
                let rect = CompositionRect(
                    x: (width - imageWidth) * project.canvas.contentPosition.x,
                    y: (height - imageHeight) * project.canvas.contentPosition.y,
                    width: imageWidth, height: imageHeight)
                presentedScreen.baseRect = rect
                presentedScreen.finalRect = rect
                presentedScreen.projectedQuad = ProjectedScreenQuad(
                    topLeft: CompositionPoint(x: rect.x, y: rect.y),
                    topRight: CompositionPoint(x: rect.x + rect.width, y: rect.y),
                    bottomRight: CompositionPoint(x: rect.x + rect.width, y: rect.y + rect.height),
                    bottomLeft: CompositionPoint(x: rect.x, y: rect.y + rect.height))
                presentedScreen.cornerRadius = 0
                presentedScreen.borderWidth = 0
                presentedScreen.shadow = nil
                presentedScreen.decoration = .none
            }
        }
        return FrameScene(
            time: sampleTime,
            canvasSize: CompositionSize(width: width, height: height),
            color: color,
            background: FrameBackgroundScene(
                source: project.canvas.backgroundSource,
                blurRadius: project.canvas.backgroundBlur * styleScale,
                patternScale: project.canvas.patternScale,
                patternOpacity: project.canvas.patternOpacity
            ),
            screen: presentedScreen,
            camera: insertedNow ? nil : camera,
            cursor: insertedNow ? nil : cursor,
            keyboardHint: project.timeline.showsKeyboardHints == true && !insertedNow
                ? pointerTrack?.keyboardHint(at: sampleTime, edits: project.timeline.keyboardEdits,
                                             style: project.timeline.keyboardHintStyle) : nil,
            stickers: stickers,
            stickerBackdrop: stickerSample.backdrop,
            animations: animations,
            subtitle: subtitle,
            videos: videos,
            layerOrder: order,
            insertedMotion: playback.flatMap { playback in
                playback.media.motionPath.map {
                    FrameInsertedMotionScene(sourcePath: $0, localTime: playback.localTime, properties: playback.media.properties,
                                             elementEdits: playback.media.elementEdits, playbackRate: playback.playbackRate)
                }
            },
            insertedImage: playback.flatMap { playback in
                playback.media.imagePath.map {
                    FrameInsertedImageScene(sourcePath: $0, localTime: playback.localTime)
                }
            }
        )
    }

    private static func stickerScenes(
        _ track: StickerTransitionTrack,
        at time: TimeInterval,
        suppressesInitialEntry: Bool = false
    ) -> (stickers: [FrameStickerScene], backdrop: FrameStickerBackdropScene) {
        let sample = track.sample(at: time, suppressesInitialEntry: suppressesInitialEntry)
        let stickers = sample.stickers.map { sample in
            let clip = sample.clip
            let visibility = sample.visibility
            let transform = stickerAnimationTransform(
                preset: sample.preset,
                progress: sample.progress,
                position: clip.position,
                width: clip.width
            )
            let sourceTime = clip.sourceStart + max(time - clip.timing.startTime, 0) * clip.playbackRate
            let ink = clip.design?.inkKind == nil ? nil : clip.design
            return FrameStickerScene(
                id: clip.id,
                relativePath: clip.relativePath,
                position: clip.position,
                width: min(max(clip.width, 0.02), 2),
                rotationRadians: clip.rotationDegrees * .pi / 180,
                opacity: min(max(clip.opacity, 0), 1) * visibility,
                scale: transform.scale,
                offset: transform.offset,
                cornerRadius: max(clip.cornerRadius, 0),
                borderWidth: max(clip.borderWidth, 0),
                borderColor: clip.borderColor,
                shadowOpacity: min(max(clip.shadowOpacity, 0), 1),
                shadowRadius: max(clip.shadowRadius, 0),
                shadowOffset: CompositionPoint(
                    x: clip.shadowOffsetX,
                    y: clip.shadowOffsetY
                ),
                backdropBlur: max(clip.backdropBlur, 0) * visibility,
                backdropBlurIncludesCamera: clip.backdropBlurIncludesCamera,
                hidesScreen: clip.hidesScreen,
                hidesCamera: clip.hidesCamera,
                transitionProgress: visibility,
                layerIndex: clip.layerIndex,
                sourceTime: sourceTime,
                shadowFollowsAlpha: clip.titleCard != nil || ink != nil,
                inkDesign: ink,
                inkProgress: ink?.motion?.progress(at: sourceTime) ?? 1
            )
        }
        return (stickers, sample.backdrop)
    }

    /// Sticker motion deliberately travels from outside the canvas instead of
    /// shifting by a token 8%. `progress` is eased before it reaches this
    /// function, so entry and exit share one continuous, non-linear path.
    private static func stickerAnimationTransform(
        preset: StickerAnimationPreset,
        progress: Double,
        position: NormalizedPoint,
        width: Double
    ) -> (scale: Double, offset: NormalizedPoint) {
        let p = min(max(progress, 0), 1)
        let travel = 1 - p
        // Keep the historical generous off-canvas travel for normal stickers,
        // but extend it when a user makes the card unusually wide so no edge
        // remains visible at progress zero.
        let halfExtent = max(width, 0.02) / 2
        let outsideLeading = min(-0.85, -halfExtent - 0.06)
        let outsideTrailing = max(1.85, 1 + halfExtent + 0.06)
        let left = outsideLeading - position.x
        let right = outsideTrailing - position.x
        let top = outsideLeading - position.y
        let bottom = outsideTrailing - position.y
        var offset = NormalizedPoint(x: 0, y: 0)
        var scale = 1.0
        switch preset {
        case .none, .fade:
            break
        case .pop:
            // The target stays stable while the card accelerates out of a
            // smaller footprint; smootherStep avoids the old linear-looking
            // scale and keeps the final frame exactly at 1×.
            scale = 0.72 + p * 0.28
        case .slideLeft:
            offset.x = left * travel
        case .slideRight:
            offset.x = right * travel
        case .slideUp:
            offset.y = top * travel
        case .slideDown:
            offset.y = bottom * travel
        case .slideTopLeft:
            offset.x = left * travel
            offset.y = top * travel
        case .slideTopRight:
            offset.x = right * travel
            offset.y = top * travel
        case .slideBottomLeft:
            offset.x = left * travel
            offset.y = bottom * travel
        case .slideBottomRight:
            offset.x = right * travel
            offset.y = bottom * travel
        }
        return (scale, offset)
    }

    private struct OpeningSample {
        var opacity: Double
        var scale: Double
        var offset: CompositionPoint
        var rotationX: Double
        var rotationY: Double
        var perspective: Double
        var defocus = 0.0
        var streak = CompositionPoint(x: 0, y: 0)

        static let identity = OpeningSample(
            opacity: 1,
            scale: 1,
            offset: CompositionPoint(x: 0, y: 0),
            rotationX: 0,
            rotationY: 0,
            perspective: 0
        )
    }

    private static func flight(
        _ direction: ScreenEntrance, progress: Double, width: Double, height: Double,
        rect: CompositionRect? = nil
    ) -> OpeningSample {
        let card = rect ?? CompositionRect(x: 0, y: 0, width: width, height: height)
        let r = 1 - progress
        let vertical = direction == .top || direction == .bottom
        let sign = direction == .top || direction == .left ? -1.0 : 1.0
        let edge = vertical ? (sign > 0 ? height - card.y : card.y + card.height)
            : (sign > 0 ? width - card.x : card.x + card.width)
        let distance = max(edge, 0) + 0.18 * (vertical ? height : width)
        let travel = sign * distance * r
        let arc = 4 * progress * r
        // Let translation lead, so the face of the card is still turning
        // when it reaches the frame and settles without a spring rebound.
        let turn = r * (1 + 1.7 * progress)
        var sample = OpeningSample(opacity: min(1, 5 * progress), scale: 1 - 0.19 * turn,
            offset: CompositionPoint(x: vertical ? -width * 0.024 * arc : travel,
                                     y: vertical ? travel : height * 0.07 * arc),
            rotationX: (vertical ? 21 * sign : -7) * turn,
            rotationY: (vertical ? -6 : 29 * sign) * turn, perspective: 0.76 * turn)
        let sweep = 0.007 * arc * min(width, height)
        sample.streak = CompositionPoint(x: vertical ? 0 : sweep, y: vertical ? sweep : 0)
        return sample
    }

    private static func openingSample(
        for element: OpeningSequenceElement,
        sequence: OpeningSequence,
        activeElements: [OpeningSequenceElement],
        at time: TimeInterval,
        canvasWidth: Double,
        canvasHeight: Double
    ) -> OpeningSample {
        guard sequence.isEnabled,
              time < sequence.duration,
              let index = activeElements.firstIndex(of: element) else {
            return .identity
        }
        let effectiveStagger = min(
            sequence.stagger,
            sequence.maximumStagger(for: activeElements.count)
        )
        let lastDelay = effectiveStagger * Double(max(activeElements.count - 1, 0))
        let itemDuration = max(
            sequence.duration - lastDelay,
            OpeningSequence.minimumElementDuration
        )
        let start = effectiveStagger * Double(index)
        let linear = min(max((time - start) / itemDuration, 0), 1)
        let eased = sequence.preset.progress(linear, curve: sequence.motionCurve)
        let opacity = ElementMotionEvaluator.progress(
            min(linear * 1.65, 1),
            curve: sequence.motionCurve
        )
        let remaining = 1 - eased
        // Translation settles quickly enough to feel responsive, while a 3D
        // pose needs to remain visible after the card enters the canvas. The
        // former shared quartic falloff reduced tilt to almost zero before the
        // first useful on-canvas frame.
        let rotationRemaining = pow(1 - linear, 1.5)
        let overshoot = 1 + 1.35 * pow(linear - 1, 3) + 0.35 * pow(linear - 1, 2)
        let scaleStart: Double
        let initialOffset: CompositionPoint
        let rotationX: Double
        let rotationY: Double
        let perspective: Double
        switch (sequence.preset, element) {
        case (.spotlight, _), (.triptych, _), (.headline, _):
            return .identity
        case (.rise3D, .screen), (.orbit3D, .screen):
            return flight(sequence.preset == .rise3D ? .bottom : .left, progress: eased,
                width: canvasWidth, height: canvasHeight)
        case (.focusIn, .screen):
            var sample = OpeningSample.identity
            sample.scale = 1 + 0.14 * remaining
            sample.rotationX = -5 * remaining
            sample.rotationY = 8 * remaining
            sample.defocus = 15 * remaining * remaining
            return sample
        case (.rise3D, _), (.orbit3D, _), (.focusIn, _):
            var sample = OpeningSample.identity
            sample.opacity = min(1, eased * 1.6)
            sample.scale = 1 - (element == .camera ? 0.14 : 0.06) * remaining
            sample.offset.y = canvasHeight * (element == .camera ? 0.075 : 0.035) * remaining
            return sample
        case (.converge, .screen):
            scaleStart = 0.72
            initialOffset = CompositionPoint(x: -canvasWidth * 1.05, y: -canvasHeight * 0.62)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.converge, .camera):
            scaleStart = 0.58
            initialOffset = CompositionPoint(x: canvasWidth * 1.12, y: canvasHeight * 0.72)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.converge, .stickers):
            scaleStart = 0.62
            initialOffset = CompositionPoint(x: -canvasWidth * 1.30, y: -canvasHeight * 0.70)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.sideSlide, .screen):
            scaleStart = 0.94
            initialOffset = CompositionPoint(x: -canvasWidth * 1.12, y: 0)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.sideSlide, .camera):
            scaleStart = 0.88
            initialOffset = CompositionPoint(x: canvasWidth * 1.15, y: 0)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.sideSlide, .stickers):
            scaleStart = 0.9
            initialOffset = CompositionPoint(x: -canvasWidth * 1.35, y: 0)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.light3D, .screen):
            scaleStart = 0.80
            initialOffset = CompositionPoint(x: -canvasWidth * 1.05, y: canvasHeight * 0.08)
            rotationX = 9 * rotationRemaining
            rotationY = -22 * rotationRemaining
            perspective = 0.72 * rotationRemaining
        case (.light3D, .camera):
            scaleStart = 0.72
            initialOffset = CompositionPoint(x: canvasWidth * 1.10, y: canvasHeight * 0.16)
            rotationX = 0
            rotationY = 0
            perspective = 0
        case (.light3D, .stickers):
            scaleStart = 0.76
            initialOffset = CompositionPoint(x: -canvasWidth * 1.30, y: -canvasHeight * 0.12)
            rotationX = 0
            rotationY = 0
            perspective = 0
        }
        let settledScale = min(max(overshoot, 0), 1.04)
        return OpeningSample(
            opacity: opacity,
            scale: scaleStart + (settledScale - scaleStart) * eased,
            offset: CompositionPoint(
                x: initialOffset.x * remaining,
                y: initialOffset.y * remaining
            ),
            rotationX: rotationX,
            rotationY: rotationY,
            perspective: perspective
        )
    }

    private static func openingRect(
        _ rect: CompositionRect,
        sample: OpeningSample
    ) -> CompositionRect {
        let width = rect.width * sample.scale
        let height = rect.height * sample.scale
        return CompositionRect(
            x: rect.midX - width / 2 + sample.offset.x,
            y: rect.midY - height / 2 + sample.offset.y,
            width: width,
            height: height
        )
    }

    private static func smootherStep(_ value: Double) -> Double {
        let x = min(max(value, 0), 1)
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    /// Keep privacy and presentation semantics explicit. Ordinary redaction
    /// defaults to `.none`; authored linear/smooth transitions are evaluated
    /// identically by preview and export, with independently hard edges when
    /// either duration is zero.
    private static func overlayEffectProgress(
        timing: OverlayTiming,
        style: MosaicTransitionStyle,
        enterDuration: TimeInterval,
        exitDuration: TimeInterval,
        at time: TimeInterval
    ) -> Double {
        guard timing.duration > 0 else { return 0 }
        guard style != .none else { return 1 }
        let elapsed = max(time - timing.startTime, 0)
        let remaining = max(timing.endTime - time, 0)
        let linearEnter = enterDuration > 0
            ? min(max(elapsed / enterDuration, 0), 1)
            : 1
        let linearExit = exitDuration > 0
            ? min(max(remaining / exitDuration, 0), 1)
            : 1
        let enter: Double
        let exit: Double
        switch style {
        case .none:
            return 1
        case .linear:
            enter = linearEnter
            exit = linearExit
        case .smooth:
            enter = smootherStep(linearEnter)
            exit = smootherStep(linearExit)
        }
        return min(enter, exit)
    }

    private static func screenDecoration(
        style: ScreenFrameStyle,
        frameScale: Double,
        toolbarScale: Double,
        outerCornerRadius: Double?,
        contentCornerRadius: Double?,
        title: String,
        browserAddress: String,
        geometry: ScreenSceneEvaluation,
        styleScale: Double,
        groupScale: Double = 1
    ) -> FrameScreenDecoration {
        guard style != .none else { return .none }
        let authoredFrameScale = min(max(frameScale, 0.6), 1.6)
        let motionScale = max(
            geometry.manualScale * geometry.viewport.scale * groupScale,
            0.000_1
        )
        let scale = max(
            styleScale * motionScale * authoredFrameScale,
            0.000_1
        )
        let authoredInsets = ScreenFrameGeometry.decorationInsetsAtScaleOne(
            style: style,
            frameScale: frameScale,
            toolbarScale: toolbarScale,
            fittedWidth: geometry.fittedRect.width,
            fittedHeight: geometry.fittedRect.height,
            styleScale: styleScale
        )
        let topInset = authoredInsets.top * motionScale
        let rightInset = authoredInsets.right * motionScale
        let bottomInset = authoredInsets.bottom * motionScale
        let leftInset = authoredInsets.left * motionScale
        let outerRect = CompositionRect(
            x: geometry.finalRect.x - leftInset,
            y: geometry.finalRect.y - topInset,
            width: geometry.finalRect.width + leftInset + rightInset,
            height: geometry.finalRect.height + topInset + bottomInset
        )
        // A slight overlap fills the source's rounded top-corner cutouts while
        // preserving the exact content rectangle and crop calculation.
        let toolbarRect = CompositionRect(
            x: outerRect.x,
            y: outerRect.y,
            width: outerRect.width,
            height: topInset + min(2 * scale, topInset * 0.08)
        )
        let isDark = style == .windowDark || style == .browserDark
            || style == .devicePhone || style == .deviceTablet
            || style == .devicePhonePortrait || style == .devicePhoneLandscape
            || style == .deviceTabletPortrait || style == .deviceTabletLandscape
        let kind: FrameScreenChromeKind = switch style {
        case .browserLight, .browserDark: .browser
        case .devicePhone:
            geometry.finalRect.width >= geometry.finalRect.height
                ? .devicePhoneLandscape : .devicePhonePortrait
        case .deviceTablet:
            geometry.finalRect.width >= geometry.finalRect.height
                ? .deviceTabletLandscape : .deviceTabletPortrait
        case .devicePhonePortrait: .devicePhonePortrait
        case .devicePhoneLandscape: .devicePhoneLandscape
        case .deviceTabletPortrait: .deviceTabletPortrait
        case .deviceTabletLandscape: .deviceTabletLandscape
        case .windowLight, .windowDark, .none: .window
        }
        let authoredOuterRadius = min(max(
            outerCornerRadius ?? style.defaultOuterCornerRadius,
            0
        ), 160)
        let authoredContentRadius = min(max(
            contentCornerRadius ?? style.defaultContentCornerRadius,
            0
        ), 160)
        let resolvedOuterRadius: Double
        let resolvedContentRadius: Double
        if kind.isDevice {
            let contentShortEdge = min(geometry.finalRect.width, geometry.finalRect.height)
            let bezel = min(topInset, leftInset)
            let nativeContentRadius = contentShortEdge * (kind.isPhone ? 0.145 : 0.034)
            let contentFactor = authoredContentRadius / max(style.defaultContentCornerRadius, 1)
            let outerFactor = authoredOuterRadius / max(style.defaultOuterCornerRadius, 1)
            resolvedContentRadius = nativeContentRadius * contentFactor
            resolvedOuterRadius = (nativeContentRadius + bezel) * outerFactor
        } else {
            resolvedContentRadius = authoredContentRadius * scale
            resolvedOuterRadius = authoredOuterRadius * scale
        }
        let outerCornerRadius = min(
            resolvedOuterRadius,
            min(outerRect.width, outerRect.height) / 2
        )
        let contentCornerRadius = min(
            resolvedContentRadius,
            min(geometry.finalRect.width, geometry.finalRect.height) / 2
        )
        return .chrome(
            FrameScreenChromeScene(
                kind: kind,
                outerRect: outerRect,
                toolbarRect: toolbarRect,
                contentRect: geometry.finalRect,
                outerCornerRadius: outerCornerRadius,
                contentCornerRadius: contentCornerRadius,
                surfaceColor: isDark
                    ? HexColor(rgb24: 0x1E_1E_21)
                    : HexColor(rgb24: 0xEE_EE_F0),
                toolbarColor: isDark
                    ? HexColor(rgb24: 0x2C_2C_30)
                    : HexColor(rgb24: 0xF7_F7_F8),
                separatorColor: isDark
                    ? HexColor(rgb24: 0x16_16_18)
                    : HexColor(rgb24: 0xDD_DD_E1),
                fieldColor: isDark
                    ? HexColor(rgb24: 0x3B_3B_40)
                    : HexColor(rgb24: 0xE8_E8_EC),
                glyphColor: isDark
                    ? HexColor(rgb24: 0xA4_A4_AB)
                    : HexColor(rgb24: 0x6E_6E_76),
                title: title,
                browserAddress: browserAddress
            )
        )
    }

    private static func cursorScene(
        sample: PointerSample?,
        project: RecorderProject,
        metrics: CursorAssetMetrics?,
        metricsByAssetID: [CursorAssetID: CursorAssetMetrics],
        frameRate: Int,
        screen: FrameScreenScene,
        canvasSize: CompositionSize
    ) -> FrameCursorScene? {
        guard let sample else { return nil }
        let styleID = project.cursorStyle.assetID
        let shape = styleID.resolving(recorded: sample.recordedCursorAssetID)
        let assetID = metricsByAssetID[shape] == nil && styleID.isIllustrated ? styleID : shape
        guard let metrics = metricsByAssetID[assetID] ?? metrics else { return nil }
        let crop = screen.sourceCrop.clamped()
        guard let point = screen.pointerOnScreenPlane(sample.location) else { return nil }
        let content = screen.sourceContentRect
        guard let layout = CursorRenderGeometry.layout(
            pointer: point,
            canvasShortEdge: canvasSize.shortEdge,
            styleSize: project.cursorStyle.size,
            metrics: metrics
        ) else { return nil }
        var scene = FrameCursorScene(
            assetID: assetID,
            metrics: metrics,
            layout: layout,
            isClicking: sample.isClicking,
            clickPhase: sample.clickPhase,
            clickStyle: project.cursorStyle.clickEffectStyle,
            clickColor: project.cursorStyle.clickColor,
            clickOpacity: project.cursorStyle.clickOpacity,
            clickScale: project.cursorStyle.clickScale,
            rotationRadians: sample.rotationRadians,
            pressScale: sample.pressScale,
            shadow: FrameShadow(
                opacity: 0.42,
                radius: max(layout.clickEffectHeight * 1.5 / 44, 0.5),
                offset: CompositionPoint(
                    x: 0,
                    y: max(layout.clickEffectHeight / 44, 0.5)
                )
            )
        )
        var vx = sample.velocity.x * content.width / crop.width
        var vy = sample.velocity.y * content.height / crop.height
        if let transform = screen.mediaTransform {
            let delta = transform.forward(.init(x: 0.5 + sample.velocity.x / crop.width,
                                                y: 0.5 + sample.velocity.y / crop.height))
            vx = (delta.x - 0.5) * content.width
            vy = (delta.y - 0.5) * content.height
        }
        // A short shutter, capped relative to the sprite. Only the glyph is
        // exposed, not the recorded click ring or the underlying screen.
        let distance = hypot(vx, vy) / Double(max(24, frameRate))
        scene.blurRadius = min(layout.size.height * 0.20, max(0, distance * 0.22 - 0.45))
        scene.blurAngle = atan2(-vy, vx)
        return scene
    }

}
