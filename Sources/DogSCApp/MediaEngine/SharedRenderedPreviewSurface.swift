import AppKit
import AVFoundation
import CoreImage
import Metal
import os
import QuartzCore
import RecorderCore
import SwiftUI

struct SharedRenderedPreviewView: NSViewRepresentable {
    var presentationMode = 0
    var holdsDisplayedFrame = false
    var awaitingCameraFrame = false
    var assetRootURL: URL? = nil
    var motionStarts: [PreviewMotionStart] = []
    var overlayIndex: OverlayPlaybackIndex? = nil
    let screenOutput: AVPlayerItemVideoOutput?
    let cameraOutput: AVPlayerItemVideoOutput?
    let renderTick: EditorPlaybackRenderTick?
    /// The exact evaluated frame contract used by export.
    let renderPlan: FrameRenderPlan
    /// Evaluation at the playhead. This drives colour/resource identity while
    /// interaction overlays use the corresponding scene in `CanvasPreviewLayout`.
    let semanticScene: FrameScene
    var effectPrewarmPlans: [FrameRenderPlan] = []
    let pausedScreenImage: NSImage?
    let pausedCameraImage: NSImage?
    let wallpaperImage: NSImage?
    let wallpaperVideoURL: URL?
    var sceneWallpapers: [String: EditorSceneWallpaper] = [:]
    var defaultWallpaperKey: String? = nil
    let stickerImages: [String: NSImage]
    /// 拖动摄像头期间由 SwiftUI 覆盖层直接绘制摄像头内容（与选择框同坐标、零滞后），
    /// 合成帧里暂时不含摄像头层，避免滞后残影（拖得越远越明显的“闪烁/两个影”）。
    let suppressCameraContent: Bool
    let suppressScreenContent: Bool
    var playbackController: EditorPlaybackController? = nil
    var playbackSource: PreviewPlaybackSource? = nil
    var playbackFrameProvider: SharedPreviewPlaybackFrameProvider? = nil
    var onCameraContentApplied: (() -> Void)? = nil
    var onScreenContentApplied: (() -> Void)? = nil
    var onSleepCoverChanged: PreviewSleepCoverHandler? = nil

    func makeNSView(context: Context) -> SharedRenderedPreviewNSView {
        let view = SharedRenderedPreviewNSView()
        update(view)
        return view
    }

    func updateNSView(_ view: SharedRenderedPreviewNSView, context: Context) {
        update(view)
    }

    static func dismantleNSView(_ view: SharedRenderedPreviewNSView, coordinator: Void) {
        view.invalidate()
    }

    private func update(_ view: SharedRenderedPreviewNSView) {
        view.onSleepCoverChanged = onSleepCoverChanged
        view.holdDisplayedFrame(holdsDisplayedFrame)
        guard !holdsDisplayedFrame else { return }
        view.preparePresentationTransition()
        view.configurePlayback(
            controller: playbackController,
            frameProvider: playbackFrameProvider
        )
        view.update(
            screenOutput: screenOutput,
            cameraOutput: cameraOutput,
            renderTick: renderTick,
            renderPlan: renderPlan,
            semanticScene: semanticScene,
            effectPrewarmPlans: effectPrewarmPlans,
            pausedScreenImage: pausedScreenImage,
            pausedCameraImage: pausedCameraImage, awaitingCameraFrame: awaitingCameraFrame,
            wallpaperImage: wallpaperImage,
            wallpaperVideoURL: wallpaperVideoURL,
            sceneWallpapers: sceneWallpapers,
            defaultWallpaperKey: defaultWallpaperKey,
            stickerImages: stickerImages,
            suppressCameraContent: suppressCameraContent,
            suppressScreenContent: suppressScreenContent,
            playbackSource: playbackSource,
            assetRootURL: assetRootURL, motionStarts: motionStarts, overlayIndex: overlayIndex
        )
        view.onCameraContentApplied = onCameraContentApplied
        view.onScreenContentApplied = onScreenContentApplied
    }
}

@MainActor
final class SharedRenderedPreviewNSView: NSView {
    weak var playbackController: EditorPlaybackController?
    private var previousPlaying: Bool?
    private(set) var holdsDisplayedFrame = false
    private var playbackFrameProvider: SharedPreviewPlaybackFrameProvider?
    let engine = SharedPreviewEngine()
    private let windowVisibilityController = SharedPreviewWindowVisibilityController()
    private var input: PreviewEngineInput?
    private var imageCache: [ObjectIdentifier: (NSImage, CIImage)] = [:]
    private var usedImages = Set<ObjectIdentifier>()
    var onCameraContentApplied: (() -> Void)?
    var onScreenContentApplied: (() -> Void)?
    var onSleepCoverChanged: PreviewSleepCoverHandler?
    var presentationIsSuspended: Bool { windowVisibilityController.isSuspended }
    var presentationEpochID: UInt64 { engine.mailbox.epoch }
    var previewRetirementGeneration: UInt64 { engine.mailbox.retirementGeneration }

    override func makeBackingLayer() -> CALayer { Self.makePreviewMetalLayer() }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        _ = CursorAssetLibrary.renderAssets // Capture system cursor images on AppKit's thread.
        let presented = EditorMainDelivery<PreviewFrameReadiness> { [weak self] event in
            guard let self, self.presentationEpochID == event.epoch else { return }
            self.windowVisibilityController.previewFrameBecameReady(epochID: event.epoch)
            WindowAppearanceTransition.previewFramePresented()
            if event.revision == self.engine.mailbox.configurationRevision {
                if event.includesCamera { self.onCameraContentApplied?() }
                if event.includesScreen { self.onScreenContentApplied?() }
            }
        }
        engine.onFrameReady = { presented.send($0) }
        engine.onRetired = { [weak self] request in
            EditorMainRunLoop.perform { [weak self] in
                guard let self, let layer = request.layer else { return }
                self.finalizePreviewBackingLayerRetirement(layer, generation: request.generation)
            }
        }
    }
    required init?(coder: NSCoder) { nil }
    private var windowResizeObservers: [NSObjectProtocol] = []
    private var isWindowLiveResizingOrZooming: Bool {
        guard let window else { return false }
        return window.inLiveResize
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        guard !isWindowLiveResizingOrZooming else { return }
        guard input?.bounds != bounds else { return }
        renderCurrentFrame()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowResizeObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowResizeObservers.removeAll()
        windowVisibilityController.attach(to: self)
        if let window {
            MotionElementEditor.onLiveDragChange = { [weak self] in self?.renderCurrentFrame() }
            let center = NotificationCenter.default
            for name in [NSWindow.didEndLiveResizeNotification, NSWindow.didChangeScreenNotification] {
                windowResizeObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.renderCurrentFrame() }
                })
            }
            input?.source?.preparation?.load.setDisplayRate(window.screen?.maximumFramesPerSecond ?? 60)
        }
    }
    func configurePlayback(controller: EditorPlaybackController?, frameProvider: SharedPreviewPlaybackFrameProvider?) {
        if playbackController !== controller {
            playbackController?.removeNativeTimelineObserver(self)
            playbackController = controller
            previousPlaying = nil
            controller?.addNativeTimelineObserver(self)
        }
        playbackFrameProvider = frameProvider
    }
    // Retain the last Metal drawable, including its original overlays.
    // Replaying a new edit against a retiring player flashes an unrelated
    // clip on screen. Invalidate queued work only on entering the hold.
    func holdDisplayedFrame(_ hold: Bool) {
        guard holdsDisplayedFrame != hold else { return }
        holdsDisplayedFrame = hold
        if hold { engine.suspend(.playbackPaused) }
    }
    func preparePresentationTransition() { layer?.removeAnimation(forKey: "cropPresentation") }
    func suspendRendering() { engine.suspend() }
    func invalidate() {
        windowResizeObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowResizeObservers.removeAll()
        windowVisibilityController.invalidate()
        playbackController?.removeNativeTimelineObserver(self)
        playbackController = nil; playbackFrameProvider = nil; input = nil
        imageCache.removeAll()
        engine.invalidate()
        // A dismantled view releases its backing layer. Retirement is for a
        // suspended view that stays alive, not a second job after shutdown.
        wantsLayer = false
    }
    func renderCurrentFrame() {
        guard !holdsDisplayedFrame, var input else { return }
        // Geometry and live drag updates reuse the last scene. A pause needs
        // a new scene and tick from update(), not that scene at a new mode.
        if input.source != nil, playbackController?.isPlaying == false { return }
        input.layer = layer as? CAMetalLayer
        input.bounds = bounds
        input.backingScale = window?.backingScaleFactor ?? 2
        input.suspended = presentationIsSuspended
        input.liveDrag = MotionElementEditor.liveDrag
        input.source?.preparation?.load.setDisplayRate(window?.screen?.maximumFramesPerSecond ?? 60)
        self.input = input
        engine.configure(input)
    }
    func update(screenOutput: AVPlayerItemVideoOutput?, cameraOutput: AVPlayerItemVideoOutput?,
                renderTick: EditorPlaybackRenderTick?,
                renderPlan: FrameRenderPlan, semanticScene: FrameScene, effectPrewarmPlans: [FrameRenderPlan],
                pausedScreenImage: NSImage?, pausedCameraImage: NSImage?, awaitingCameraFrame: Bool = false, wallpaperImage: NSImage?,
                wallpaperVideoURL: URL?, sceneWallpapers: [String: EditorSceneWallpaper], defaultWallpaperKey: String?,
                stickerImages: [String: NSImage], suppressCameraContent: Bool, suppressScreenContent: Bool,
                playbackSource: PreviewPlaybackSource? = nil,
                assetRootURL: URL? = nil, motionStarts: [PreviewMotionStart] = [],
                overlayIndex: OverlayPlaybackIndex? = nil) {
        usedImages.removeAll(keepingCapacity: true)
        let pausedScreen = convert(pausedScreenImage), pausedCamera = convert(pausedCameraImage)
        let wallpaper = convert(wallpaperImage)
        let wallpapers = sceneWallpapers.mapValues { PreviewSceneWallpaper(image: convert($0.image), videoURL: $0.videoURL) }
        let stickers = stickerImages.compactMapValues { convert($0) }
        imageCache = imageCache.filter { usedImages.contains($0.key) }
        let source = playbackSource ?? playbackController?.previewPlaybackSource
        source?.preparation?.load.setDisplayRate(window?.screen?.maximumFramesPerSecond ?? 60)
        // Play intent arrives before the transport has finished seeking. Use
        // the paused pixels until there is a live source to replace them.
        let usesPausedFrame = source == nil && playbackController?.hoverPreviewTime == nil
        input = PreviewEngineInput(layer: layer as? CAMetalLayer, bounds: bounds,
            backingScale: window?.backingScaleFactor ?? 2, suspended: presentationIsSuspended,
            source: source, provider: playbackFrameProvider,
            screenOutput: screenOutput, cameraOutput: cameraOutput, tick: renderTick, paused: usesPausedFrame,
            plan: renderPlan, scene: semanticScene, prewarm: effectPrewarmPlans,
            pausedScreen: pausedScreen, pausedCamera: pausedCamera, wallpaper: wallpaper,
            wallpaperVideo: wallpaperVideoURL, sceneWallpapers: wallpapers, defaultWallpaperKey: defaultWallpaperKey,
            stickers: stickers, suppressCamera: suppressCameraContent, suppressScreen: suppressScreenContent,
            liveDrag: MotionElementEditor.liveDrag, assetRootURL: assetRootURL?.standardizedFileURL, motionStarts: motionStarts,
            overlayIndex: overlayIndex,
            isPointerPreview: playbackController?.scrubIsActive == true || playbackController?.hoverPreviewTime != nil,
            awaitingCameraFrame: usesPausedFrame && awaitingCameraFrame)
        // During native window zoom or live border drag, let CAMetalLayer
        // hardware-scale the existing crisp drawable at 0 ms instead of
        // reallocating 4K Metal textures on every animation tick.
        if isWindowLiveResizingOrZooming, playbackController?.isPlaying != true { return }
        if let input { engine.configure(input) }
    }
    private func convert(_ image: NSImage?) -> CIImage? {
        guard let image else { return nil }
        let id = ObjectIdentifier(image)
        usedImages.insert(id)
        if let cached = imageCache[id] { return cached.1 }
        var rect = CGRect(origin: .zero, size: image.size)
        let converted = image.cgImage(forProposedRect: &rect, context: nil, hints: nil).map(CIImage.init(cgImage:))
            ?? image.tiffRepresentation.flatMap(CIImage.init(data:))
        if let converted { imageCache[id] = (image, converted) }
        return converted
    }
}

extension SharedRenderedPreviewNSView: EditorPlaybackTimelineObserver {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        guard !holdsDisplayedFrame else {
            previousPlaying = snapshot.isPlaying
            return
        }
        if previousPlaying == true && !snapshot.isPlaying {
            engine.suspend(.playbackPaused)
        } else if snapshot.isPlaying && !snapshot.isSeeking,
                  let playbackController,
                  input?.source == nil
                      || input?.source?.discontinuityID != playbackController.discontinuityID
                      || input?.source?.generation != playbackController.endpoints?.generation,
                  var currentInput = input,
                  let liveSource = playbackController.previewPlaybackSource,
                  currentInput.tick?.mediaGeneration == liveSource.generation,
                  currentInput.screenOutput === playbackController.endpoints?.screenOutput,
                  currentInput.cameraOutput === playbackController.endpoints?.cameraOutput {
            // Immediate handoff the instant an async seek-before-play (or live
            // seek while playing) finishes and AVPlayer starts audio, without
            // waiting for SwiftUI's next update pass to deliver CMTimebase.
            currentInput.source = liveSource
            currentInput.provider = playbackFrameProvider ?? currentInput.provider
            currentInput.paused = false
            currentInput.pausedScreen = nil
            currentInput.pausedCamera = nil
            currentInput.awaitingCameraFrame = false
            currentInput.layer = layer as? CAMetalLayer
            currentInput.bounds = bounds
            currentInput.backingScale = window?.backingScaleFactor ?? 2
            currentInput.suspended = presentationIsSuspended
            input = currentInput
            engine.configure(currentInput)
        }
        previousPlaying = snapshot.isPlaying
    }
}
