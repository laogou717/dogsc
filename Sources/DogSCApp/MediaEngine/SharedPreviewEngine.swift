import AppKit
import AVFoundation
import CoreImage
import Metal
import os
import QuartzCore
import RecorderCore

/// All mutable frame/resource state below belongs to renderQueue. UI updates
/// arrive as immutable snapshots; frame scheduling never waits for MainActor.
final class SharedPreviewEngine: NSObject, @unchecked Sendable {
    let mailbox = PreviewEngineMailbox()
    private var activeRevision: UInt64 = 0
    private var activeEpoch: UInt64 = 0
    private var assetRootURL: URL?
    private var layer: CAMetalLayer?
    var bounds = CGRect.zero
    var backingScale: CGFloat = 2
    private var liveMotionDrag: MotionElementEditor.LiveDrag?
    private var currentDrawable: (any CAMetalDrawable)?
    var onDrawablePresented: (@Sendable (CFTimeInterval, TimeInterval) -> Void)?
#if DEBUG
    /// Report accepted camera sample times, not just the player's requested rate.
    var onCameraSample: (@Sendable (TimeInterval, TimeInterval, CVPixelBuffer) -> Void)?
#endif
    var onProgress: (@Sendable (EditorPlaybackRenderTick) -> Void)?
    var onFrameReady: (@Sendable (PreviewFrameReadiness) -> Void)?
    var onRetired: (@Sendable (PreviewLayerRetirementRequest) -> Void)?
    private var isPointerPreview = false
    private var pausedRetryAttempt = 0
    private var cameraSeekPending = false
    private var cameraSeekSerial: UInt64 = 0
    private var pendingRetirement: PreviewLayerRetirementRequest?
    private lazy var displayDriver = PreviewDisplayDriver { [weak self] frame in
        guard let self else { return }
        guard let frame else {
            self.renderQueue.async { [weak self] in self?.drawableUnavailable() }
            return
        }
        if self.mailbox.request(frame) { self.enqueueDrain() }
    }

    func configure(_ input: PreviewEngineInput) {
        if mailbox.configure(input) { enqueueDrain() }
    }
    private func enqueueDrain() {
        renderQueue.async { [weak self] in self?.drain() }
    }
    private func drain() {
        let work = mailbox.take()
        if let configuration = work.configuration {
            let input = configuration.input
            pendingEffectPreparation = nil
            if activeEpoch != configuration.epoch {
                resetMotionLookahead()
                lastSubmittedSignature = nil
            }
            activeRevision = configuration.revision; activeEpoch = configuration.epoch
            isPointerPreview = input.isPointerPreview
            awaitingCameraFrame = input.awaitingCameraFrame
            pausedRetryAttempt = 0
            layer = input.layer; bounds = input.bounds; backingScale = input.backingScale
            assetRootURL = input.assetRootURL
            overlayIndex = input.overlayIndex
            presentationIsSuspended = input.suspended
            if input.suspended { releaseMotionBuffers() }
            if playbackSource?.clock !== input.source?.clock
                || playbackSource?.cameraPlayer !== input.source?.cameraPlayer
                || playbackSource?.discontinuityID != input.source?.discontinuityID {
                cameraSeekSerial &+= 1; cameraSeekPending = false
            }
            playbackSource = input.source; playbackFrameProvider = input.provider
            liveMotionDrag = input.liveDrag
            let nextMotionStarts = input.motionStarts.sorted { $0.time < $1.time }
            if nextMotionStarts != motionStarts {
                motionStarts = nextMotionStarts
                motionEnds.removeAll(keepingCapacity: true)
                for start in motionStarts {
                    guard let end = start.localEnd else { continue }
                    if let id = start.overlayID { motionEnds[.overlay(id)] = end }
                    if let id = start.segmentID { motionEnds[.mainTrack(id)] = end }
                }
                resetMotionLookahead()
            }
            if pendingRetirement?.generation != previewRetirementGeneration { pendingRetirement = nil }
            displayDriver.configure(layer: layer, active: !input.suspended && input.source != nil && !input.paused)
            update(screenOutput: input.screenOutput, cameraOutput: input.cameraOutput,
                renderTick: input.tick, usesPausedFrame: input.paused,
                renderPlan: input.plan, semanticScene: input.scene, effectPrewarmPlans: input.prewarm,
                pausedScreenImage: input.pausedScreen, pausedCameraImage: input.pausedCamera,
                wallpaperImage: input.wallpaper, wallpaperVideoURL: input.wallpaperVideo,
                sceneWallpapers: input.sceneWallpapers, defaultWallpaperKey: input.defaultWallpaperKey,
                stickerImages: input.stickers, suppressCameraContent: input.suppressCamera,
                suppressScreenContent: input.suppressScreen)
        }
        if let request = pendingRetirement, request.generation == previewRetirementGeneration,
           let frame = work.frame, frame.drawable.layer === request.layer,
           frame.drawable.texture.width == 2, frame.drawable.texture.height == 2 {
            pendingRetirement = nil
            presentTinyRetirementDrawable(request, drawable: frame.drawable)
            return
        }
        guard !presentationIsSuspended else { return }
        if work.frame != nil, let source = playbackSource, CMTimebaseGetEffectiveRate(source.clock) <= 0 {
            source.cameraPlayer?.pause()
            wallpaperVideoPlayback.synchronize(to: nil)
        }
        if let frame = work.frame, frame.drawable.layer === layer,
           let source = playbackSource, let provider = playbackFrameProvider,
           activeEpoch == presentationEpochID,
           let tick = source.tick(target: frame.presentationTime) {
            synchronizeCamera(source, tick: tick)
            let began = CACurrentMediaTime()
            let evaluated = provider(tick)
            applyFrameContract(renderTick: tick, usesPausedFrame: false,
                renderPlan: evaluated.renderPlan, semanticScene: evaluated.semanticScene, effectPrewarmPlans: [])
            currentDiagnosticFrame = frameDiagnostics?.beginFrame(epoch: activeEpoch, outputTime: tick.outputTime,
                target: frame.presentationTime, evaluationMS: (CACurrentMediaTime() - began) * 1_000)
            currentDrawable = frame.drawable
            renderCurrentFrame()
            currentDrawable = nil
            // Diagnostic observers only. Native UI reads the transport directly.
            if let onProgress, let progress = source.tick(target: CACurrentMediaTime()) { onProgress(progress) }
        } else if playbackSource == nil {
            if work.redraw { lastSubmittedSignature = nil }
            if let frame = work.frame, frame.drawable.layer === layer {
                currentDrawable = frame.drawable
            }
            renderCurrentFrame()
            currentDrawable = nil
        }
    }
    func redraw() {
        if mailbox.request() { enqueueDrain() }
    }
    enum SuspensionReason: Sendable {
        case playbackPaused, surfaceHidden
    }

    func suspend(_ reason: SuspensionReason = .surfaceHidden) {
        let epoch = mailbox.interrupt()
        renderQueue.async { [weak self] in
            guard let self, self.presentationEpochID == epoch else { return }
            self.pendingEffectPreparation = nil
            self.resetMotionLookahead()
            self.presentationIsSuspended = true
            self.displayDriver.configure(layer: self.layer, active: false)
            self.lastSubmittedSignature = nil
            // Pausing changes the clock, but the canvas stays visible. A
            // scrub back across the cut can still use the warm WebKit page.
            if reason == .surfaceHidden {
                self.stickerLayerCache.reset()
                self.motionReplay.clear()
                self.releaseMotionBuffers()
            }
        }
    }
    func invalidate() {
        mailbox.interrupt()
        renderQueue.async { [self] in
            presentationIsSuspended = true
            displayDriver.invalidate()
            pendingRetirement = nil
            clearResources()
            playbackSource = nil; playbackFrameProvider = nil; layer = nil
        }
    }
    func retire(_ request: PreviewLayerRetirementRequest) {
        renderQueue.async { [weak self] in
            guard let self, request.generation == self.previewRetirementGeneration else { return }
            guard let previewLayer = request.layer, previewLayer.device != nil else {
                self.finishTinyRetirementDrawable(request)
                return
            }
            self.pendingRetirement = request
            previewLayer.drawableSize = CGSize(width: 2, height: 2)
            self.displayDriver.configure(layer: previewLayer, active: false)
            self.displayDriver.requestFrame()
        }
    }
    private func drawableUnavailable() {
        if let request = pendingRetirement {
            pendingRetirement = nil
            finishTinyRetirementDrawable(request)
        } else {
            retryStationaryFrame(revision: activeRevision, epoch: activeEpoch)
        }
    }
    private func didCompleteRender(_ event: PreviewFrameReadiness, completed: Bool) {
        guard event.epoch == presentationEpochID else { return }
        guard completed else {
            renderQueue.async { [weak self] in self?.retryStationaryFrame(revision: event.revision, epoch: event.epoch) }
            return
        }
        if mailbox.claimReadiness(event) { onFrameReady?(event) }
    }
    private func retryStationaryFrame(revision: UInt64, epoch: UInt64) {
        guard revision == activeRevision, epoch == presentationEpochID else { return }
        lastSubmittedSignature = nil
        guard playbackSource == nil, !presentationIsSuspended, pausedRetryAttempt < 5 else { return }
        pausedRetryAttempt += 1
        let delay = 0.016 * Double(pausedRetryAttempt)
        renderQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.activeRevision == revision, self.presentationEpochID == epoch else { return }
            self.renderCurrentFrame()
        }
    }
    private func assetURL(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return assetRootURL?.appendingPathComponent(path) ?? URL(fileURLWithPath: path)
    }
    private func applyingLiveDrag(_ edits: [String: MotionElementEdit], for target: MotionElementTarget) -> [String: MotionElementEdit] {
        guard let drag = liveMotionDrag, drag.target == target else { return edits }
        return drag.applying(to: edits)
    }
    private func synchronizeCamera(_ source: PreviewPlaybackSource, tick: EditorPlaybackRenderTick) {
        guard tick.cameraIsAvailable, let player = source.cameraPlayer else { return }
        let clockTime = CMTimebaseGetTime(source.clock)
        // A display tick can already target the first visible frame while
        // the audio timebase is still in preroll (even negative at zero).
        // Starting a video composition there can advance its clock without
        // delivering pictures. Leave the parked frame until the clock lands.
        guard clockTime.isNumeric, clockTime.seconds >= source.startTime else { return }
        let action = EditorCameraSyncPolicy.action(outputTime: clockTime.seconds, isAvailable: true,
            cameraTime: player.currentTime().seconds,
            masterRate: Float(CMTimebaseGetEffectiveRate(source.clock)),
            cameraRate: player.rate, cameraFrameRate: tick.sourceFrame?.cameraSlice.flatMap { source.cameraFrameRates[$0.sourceID] } ?? 30,
            hasPendingSeek: cameraSeekPending, force: false)
        switch action {
        case let .matchRate(rate):
            player.playAligned(rate, time: clockTime, host: CMClockGetTime(CMClockGetHostTimeClock()))
        case let .seek(time, tolerance):
            cameraSeekPending = true; cameraSeekSerial &+= 1
            let serial = cameraSeekSerial, epoch = activeEpoch
            let amount = CMTime(seconds: tolerance, preferredTimescale: 60_000)
            player.seek(to: CMTime(seconds: time, preferredTimescale: 60_000), toleranceBefore: amount, toleranceAfter: amount) { [weak self] finished in
                self?.renderQueue.async { [weak self] in
                    guard let self, self.cameraSeekSerial == serial else { return }
                    self.cameraSeekPending = false
                    guard finished, self.activeEpoch == epoch, self.presentationEpochID == epoch,
                          CMTimebaseGetEffectiveRate(source.clock) > 0 else { return }
                    player.playAligned(Float(CMTimebaseGetEffectiveRate(source.clock)), time: CMTimebaseGetTime(source.clock), host: CMClockGetTime(CMClockGetHostTimeClock()))
                }
            }
        case .none, .waitForPendingSeek, .pauseAndHide: break
        }
    }

    private(set) var playbackSource: PreviewPlaybackSource?
    var playbackFrameProvider: SharedPreviewPlaybackFrameProvider?
    // 以下成员放宽到模块内访问，仅供 SharedPreviewLayerRetirement /
    // SharedPreviewRenderPipeline 扩展使用。
    private var presentationIsSuspended = true
    private var screenOutput: AVPlayerItemVideoOutput?
    private var cameraOutput: AVPlayerItemVideoOutput?
    var renderTick: EditorPlaybackRenderTick?
    private var usesPausedFrame = false
    private var renderPlan: FrameRenderPlan?
    var semanticScene: FrameScene?
    private var effectPrewarmPlans: [FrameRenderPlan] = []
    private var suppressCameraContent = false
    private var suppressScreenContent = false
    // The clock movie under main-track HTML has no picture of its own.
    // SharedFrameRenderer supplies the actual screen from the sought page.
    private let motionBacking = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
    private var screenFrame: CIImage?
    private var screenFrameSegmentID: UUID?
    private var screenFrameSourceID: UUID?
    private var screenFrameIsInserted = false
    private var screenFrameCrop: NormalizedCrop?
    private var screenFrameGeneration: UInt64?
    private var pausedScreenFrameSegmentID: UUID?
    private var pausedScreenFrameSourceID: UUID?
    private var pausedScreenFrameIsInserted = false
    private var pausedScreenFrameCrop: NormalizedCrop?
    private var cameraFrameSourceID: UUID?
    private var pausedCameraFrameSourceID: UUID?
    private var cameraFrame: CIImage?
    private let cameraBeautyTracker = CameraBeautyTracker(runsDetectionAsynchronously: true)
    private var cameraFrameMediaGeneration: UInt64?
    private var cameraFrameDiscontinuityID: UInt64?
    private var cameraContinuity = PreviewCameraFrameContinuityPolicy()
    private var awaitingCameraFrame = false
    private var pausedScreenImage: CIImage?
    private var pausedScreenFrame: CIImage?
    private var pausedCameraImage: CIImage?
    private var pausedCameraFrame: CIImage?
    private func selectSceneWallpaper(_ source: BackgroundSource) {
        let resource = source.sceneResourceKey.flatMap { sceneWallpapers[$0] }
        let isDefault = source.sceneResourceKey == defaultWallpaperKey && source.usesWallpaperMedia
        let image = resource?.image ?? (isDefault ? defaultWallpaperImage : nil)
        let videoURL = resource?.videoURL ?? (isDefault ? defaultWallpaperVideoURL : nil)
        guard wallpaperImage !== image || wallpaperVideoURL != videoURL else { return }
        wallpaperImage = image
        wallpaperVideoURL = videoURL
        wallpaperFrame = image
        wallpaperVideoHasLiveFrame = false
        wallpaperVideoPlayback.synchronize(to: nil)
        if let videoURL, let player = sceneWallpaperPlayers[videoURL] {
            wallpaperVideoPlayback = player
        } else {
            wallpaperVideoPlayback = PreviewWallpaperVideoPlayback(enqueue: { [weak self] action in self?.renderQueue.async(execute: action) })
        }
        wallpaperRevision &+= 1
        preparedBackgroundCache.reset()
        contentRevision &+= 1
    }

    private var wallpaperImage: CIImage?
    private var wallpaperFrame: CIImage?
    private var wallpaperVideoURL: URL?
    private var wallpaperVideoHasLiveFrame = false
    private lazy var wallpaperVideoPlayback = PreviewWallpaperVideoPlayback(enqueue: { [weak self] action in self?.renderQueue.async(execute: action) })
    private var sceneWallpapers: [String: PreviewSceneWallpaper] = [:]
    private var sceneWallpaperPlayers: [URL: PreviewWallpaperVideoPlayback] = [:]
    private var defaultWallpaperKey: String?
    private var defaultWallpaperImage: CIImage?
    private var defaultWallpaperVideoURL: URL?
    private var stickerImages: [String: CIImage] = [:]
    private var stickerFrames: [String: CIImage] = [:]
    let motionReplay = MotionReplayCache()
    private var motionBuffers: [MotionElementTarget: PreviewMotionFrames] = [:]
    // Playback often stops just beyond an edit before the user scrubs back.
    // Retain one page per recent target for six seconds across that handoff.
    // The last expensive clip briefly keeps helper pages for immediate replay.
    // No snapshots, outstanding requests or decoded video are held here.
    private var parkedMotionTargets: [(target: MotionElementTarget, token: UUID)] = []

    private func releaseMotionBuffers() {
        motionBuffers.values.forEach { $0.reset() }
        motionBuffers.removeAll()
        parkedMotionTargets.removeAll()
        resetMotionLookahead()
    }

    private func parkMotion(_ target: MotionElementTarget) {
        guard !parkedMotionTargets.contains(where: { $0.target == target }) else { return }
        motionBuffers[target]?.reset(keepingPages: true)
        let token = UUID()
        parkedMotionTargets.append((target, token))
        if parkedMotionTargets.count > 3 {
            motionBuffers.removeValue(forKey: parkedMotionTargets.removeFirst().target)?.reset()
        }
        renderQueue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, let index = parkedMotionTargets.firstIndex(where: { $0.token == token }) else { return }
            parkedMotionTargets.remove(at: index)
            motionBuffers.removeValue(forKey: target)?.reset()
        }
    }

    private var upcomingMotions: [(start: TimeInterval, input: PreviewMotionInput)] = []
    private var warmingTargets = Set<MotionElementTarget>()
    private var motionLookahead: Task<Void, Never>?
    private var motionExit: (sliceID: UUID, task: Task<Void, Never>?)?
    private var lookaheadID: UInt64 = 0
    private var motionStarts: [PreviewMotionStart] = []
    private var motionEnds: [MotionElementTarget: TimeInterval] = [:]
    private var preparedMotionTarget: MotionElementTarget?
    private var lastMotionWarmTime = -Double.infinity
    /// EDT-054: latest overlay-video frame per clip and the source time it shows.
    private let videoDecoder = VideoOverlayDecoder()
    private var overlayIndex: OverlayPlaybackIndex?
    private var videoScope = VideoOverlayDecoder.Scope()
    private var videoFrames: [UUID: (path: String, time: TimeInterval, image: CIImage?, opaque: Bool)] = [:]
    private var videoSlots = PreviewVideoSlots()
    private var videoRequests: [UUID: (path: String, time: TimeInterval, token: UUID, task: Task<Void, Never>)] = [:]
    private var wallpaperRevision: UInt64 = 0
    private var preparedBackgroundCache = PreviewPreparedBackgroundCache()
    private var stickerLayerCache = PreviewStickerLayerCache()
    private var cursorAssetID: CursorAssetID?
    private var cursorFrame: CIImage?
    private var cursorFrameCache: [CursorAssetID: CIImage] = [:]
    private var contentRevision: UInt64 = 0
    var lastSubmittedSignature: PreviewVisualSignature?
    private var lastSubmittedPrewarmPlans: [FrameRenderPlan] = []
    private let frameDiagnostics = PreviewFrameDiagnostics.configured()
    private var diagnosticScreenRevision: UInt64 = 0
    private var currentDiagnosticFrame: PreviewFrameDiagnostics.Frame?

    private var colorContract: FrameColorContract?
    private var colorProfile: CoreImageFrameColorProfile?

    /// Decode pulls, resources, scene evaluation and GPU submission have one
    /// serial owner, without a MainActor acknowledgment between frames.
    /// Drain temporary Core Image/Metal Objective-C objects after each job,
    /// rather than inheriting a worker pool with no per-job drain. Submitted
    /// GPU commands retain their own resources until completion.
    let renderQueue = DispatchQueue(
        label: "cn.laogou.dogsc.preview-render",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    var renderGeneration: UInt64 { mailbox.configurationRevision }
    var presentationEpochID: UInt64 { mailbox.epoch }
    var previewRetirementGeneration: UInt64 { mailbox.retirementGeneration }
    /// 仅 renderQueue 访问的上下文缓存。
    var queueContext: CIContext?
    var queueColorContract: FrameColorContract?
    var queueCommandQueue: MTLCommandQueue?
    var pendingEffectPreparation: PreviewEffectPreparation?
    var queuePreparedEffectSignatures = Set<
        PreviewEffectPrewarmSignature
    >()

    private func clearResources() {
        pendingEffectPreparation = nil
        releaseMotionBuffers()
        motionReplay.clear()
        wallpaperVideoPlayback.invalidate()
        sceneWallpaperPlayers.values.forEach { $0.invalidate() }
        sceneWallpaperPlayers.removeAll()
        screenFrame = nil; cameraFrame = nil
        pausedScreenFrame = nil; pausedCameraFrame = nil
        wallpaperFrame = nil; stickerFrames.removeAll()
        stickerLayerCache.reset()
        overlayIndex = nil
        retainVideoResources([])
        preparedBackgroundCache.reset()
        queueContext?.clearCaches()
        queueContext = nil; queueCommandQueue = nil; queueColorContract = nil
        queuePreparedEffectSignatures.removeAll()
    }

    func update(
        screenOutput: AVPlayerItemVideoOutput?,
        cameraOutput: AVPlayerItemVideoOutput?,
        renderTick: EditorPlaybackRenderTick?,
        usesPausedFrame: Bool,
        renderPlan: FrameRenderPlan,
        semanticScene: FrameScene,
        effectPrewarmPlans: [FrameRenderPlan],
        pausedScreenImage: CIImage?,
        pausedCameraImage: CIImage?,
        wallpaperImage: CIImage?,
        wallpaperVideoURL: URL?,
        sceneWallpapers: [String: PreviewSceneWallpaper],
        defaultWallpaperKey: String?,
        stickerImages: [String: CIImage],
        suppressCameraContent: Bool,
        suppressScreenContent: Bool
    ) {
        if self.screenOutput !== screenOutput {
            self.screenOutput = screenOutput
            // A ripple edit replaces the AVPlayerItemVideoOutput before the
            // replacement decoder necessarily owns a pixel buffer. Keep the
            // last immutable CIImage visible until the new output (or the
            // exact paused-frame decoder) publishes its first frame. Clearing
            // it here exposed CAMetalLayer's black fallback on every cut.
            contentRevision &+= 1
        }
        if self.cameraOutput !== cameraOutput {
            self.cameraOutput = cameraOutput
            // The camera transport is rebuilt independently from the screen
            // transport. Retaining its last decoded frame avoids a one-frame
            // camera disappearance while both replacement players seek.
            contentRevision &+= 1
        }
        if self.pausedScreenImage !== pausedScreenImage {
            self.pausedScreenImage = pausedScreenImage
            pausedScreenFrame = pausedScreenImage
            let pausedSlice = renderTick?.sourceFrame?.screenSlice
            pausedScreenFrameSegmentID = pausedSlice?.segmentID
            pausedScreenFrameSourceID = pausedSlice?.sourceID
            pausedScreenFrameIsInserted = pausedSlice?.media != nil
            pausedScreenFrameCrop = renderPlan.scene.screen.sourceCrop
            contentRevision &+= 1
        }
        if self.pausedCameraImage !== pausedCameraImage {
            self.pausedCameraImage = pausedCameraImage
            pausedCameraFrame = pausedCameraImage
            pausedCameraFrameSourceID = renderTick?.sourceFrame?.cameraSlice?.sourceID
            contentRevision &+= 1
        }
        self.defaultWallpaperKey = defaultWallpaperKey
        defaultWallpaperImage = wallpaperImage
        defaultWallpaperVideoURL = wallpaperVideoURL
        self.sceneWallpapers = sceneWallpapers
        let urls = Set(sceneWallpapers.values.compactMap(\.videoURL) + [wallpaperVideoURL].compactMap { $0 })
        for url in Array(sceneWallpaperPlayers.keys) where !urls.contains(url) {
            sceneWallpaperPlayers.removeValue(forKey: url)?.invalidate()
        }
        for url in urls where sceneWallpaperPlayers[url] == nil {
            let player = PreviewWallpaperVideoPlayback(enqueue: { [weak self] action in self?.renderQueue.async(execute: action) })
            player.configure(url: url)
            player.onFrameAvailable = { [weak self] in self?.renderCurrentFrame() }
            sceneWallpaperPlayers[url] = player
        }
        let stickerImagesChanged = self.stickerImages.count != stickerImages.count
            || stickerImages.contains { key, image in
                self.stickerImages[key] !== image
            }
        if stickerImagesChanged {
            self.stickerImages = stickerImages
            stickerFrames = stickerImages.compactMapValues {
                $0
            }
            contentRevision &+= 1
        }
        if self.suppressCameraContent != suppressCameraContent
            || self.suppressScreenContent != suppressScreenContent {
            contentRevision &+= 1
        }

        self.suppressCameraContent = suppressCameraContent
        self.suppressScreenContent = suppressScreenContent
        applyFrameContract(
            renderTick: renderTick,
            usesPausedFrame: usesPausedFrame,
            renderPlan: renderPlan,
            semanticScene: semanticScene,
            effectPrewarmPlans: effectPrewarmPlans
        )
    }

    private func applyFrameContract(
        renderTick: EditorPlaybackRenderTick?,
        usesPausedFrame: Bool,
        renderPlan: FrameRenderPlan,
        semanticScene: FrameScene,
        effectPrewarmPlans: [FrameRenderPlan]
    ) {
        if self.renderTick?.mediaGeneration != renderTick?.mediaGeneration {
            // The controller swaps a fully prepared transport generation in
            // one turn, but AVPlayerItemVideoOutput can still need a display
            // refresh before `copyPixelBuffer` succeeds. Preserve the last
            // submitted resources across that hand-off; the first decoded
            // replacement frame atomically supersedes them below.
            contentRevision &+= 1
        } else if self.renderTick?.discontinuityID != renderTick?.discontinuityID {
            // PRE-003/PRE-005: a transport discontinuity changes time, not the
            // media resource. Keep the last valid frame visible until the
            // async exact paused frame or the first resumed video-output frame
            // arrives. Clearing it here created a deterministic black flash on
            // every play/pause transition.
            contentRevision &+= 1
        }
        if colorContract != semanticScene.color {
            colorContract = semanticScene.color
            colorProfile = try? CoreImageFrameColorProfile(contract: semanticScene.color)
            contentRevision &+= 1
        }
        self.renderTick = renderTick
        selectSceneWallpaper(semanticScene.background.source)
        wallpaperVideoPlayback.synchronize(to: renderTick, audioClock: playbackSource?.clock)
        self.usesPausedFrame = usesPausedFrame
        if usesPausedFrame { currentDiagnosticFrame = nil }
        self.renderPlan = renderPlan
        self.semanticScene = semanticScene
        self.effectPrewarmPlans = effectPrewarmPlans.map(
            SharedPreviewFramePipeline.rasterPlan
        )
    }

    func renderCurrentFrame() {
        guard !presentationIsSuspended else { return }
        if playbackSource != nil && currentDrawable == nil { return }
        guard let renderPlan, let semanticScene, let colorProfile else { return }
        guard let previewLayer = layer,
              previewLayer.device != nil else { return }
        let destinationPixelSize = CanvasPreviewRasterPolicy.drawablePixelSize(rasterCanvasSize: semanticScene.canvasSize)
        if previewLayer.isHidden || previewLayer.contentsScale != backingScale
            || previewLayer.drawableSize != destinationPixelSize
            || previewLayer.colorspace !== colorProfile.outputColorSpace {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.isHidden = false
            previewLayer.contentsScale = backingScale
            previewLayer.drawableSize = destinationPixelSize
            previewLayer.colorspace = colorProfile.outputColorSpace
            CATransaction.commit()
        }
        let currentScreenSlice = renderTick?.sourceFrame?.screenSlice
        // An image's 1 fps movie is only a clock. Its first sample can arrive
        // well after a fractional cut, so resolve the original before the
        // slice ownership check, including on a paused seek.
        let isMotionClock = semanticScene.insertedMotion != nil
            && currentScreenSlice?.media?.motionPath == semanticScene.insertedMotion?.sourcePath
            && renderTick?.sourceFrame?.usesPrimaryFrameForCamera != true
        func submit(_ job: PreviewRenderJob) -> DrawableSubmission {
            // A completion needs only the readiness flags. Don't retain every
            // source image, layer and drawable through the entire GPU queue.
            let event = PreviewFrameReadiness(epoch: job.presentationEpochID, revision: job.generation,
                includesCamera: job.includesCamera, includesScreen: job.includesScreen)
            let submitted = renderDrawable(for: job, renderCompletion: { [weak self] completed in
                self?.didCompleteRender(event, completed: completed)
            })
            if case .submitted = submitted, isMotionClock, let slice = currentScreenSlice, motionExit?.sliceID != slice.id,
               let source = playbackSource, let provider = playbackFrameProvider,
               let context = queueContext, let device = previewLayer.device,
               (0.5...2).contains(slice.outputEnd - semanticScene.time) {
                motionExit?.task?.cancel()
                let task = Self.prepareRecordingReturn(after: slice, source: source,
                    provider: provider, job: job, context: context, device: device)
                motionExit = (slice.id, task)
            }
            return submitted
        }
        // Cached video is already composited. Never block this path on a
        // placeholder movie, WebKit snapshots, camera or overlay decoders.
        if !usesPausedFrame, !isPointerPreview, !suppressScreenContent, !suppressCameraContent,
           liveMotionDrag == nil, let drawable = currentDrawable, let tick = renderTick,
           let picture = playbackSource?.timelinePreview?.picture(at: tick.outputTime) {
            let buffer = picture.buffer
            let job = PreviewRenderJob(generation: activeRevision, drawable: drawable,
                presentationEpochID: activeEpoch, diagnostics: currentDiagnosticFrame?.enqueued(),
                plan: renderPlan, effectPrewarmPlans: [],
                resources: SharedFrameRenderResources(screen: CIImage(cvPixelBuffer: buffer)),
                canvasSize: semanticScene.canvasSize, destinationPixelSize: destinationPixelSize,
                colorProfile: colorProfile, colorContract: semanticScene.color, metalLayer: previewLayer,
                isPausedFrame: false, includesCamera: true, includesScreen: true,
                playbackLoad: playbackSource?.preparation?.load ?? playbackSource?.timelinePreview?.load,
                preparedPicture: .init(buffer: buffer, time: tick.outputTime,
                    cueID: semanticScene.subtitle?.cueID, color: semanticScene.color),
                monitorSubtitle: picture.drawsSubtitle && semanticScene.layerOrder.contains(.subtitles)
                    ? semanticScene.subtitle : nil)
            lastSubmittedSignature = nil
            _ = submit(job)
            return
        }
        // Cursor, camera and subtitles share the same GPU frame and clock.
        // Playback has no per-frame AppKit/Core Animation layer transaction.
        if let assetID = renderPlan.scene.cursor?.assetID,
           cursorAssetID != assetID || cursorFrame == nil {
            cursorAssetID = assetID
            if let cached = cursorFrameCache[assetID] {
                cursorFrame = cached
            } else if let rendered = CursorAssetLibrary.resolvedAsset(for: assetID)?.renderSource()?.image {
                cursorFrameCache[assetID] = rendered
                cursorFrame = rendered
            } else {
                cursorFrame = nil
            }
            contentRevision &+= 1
        }

        let decoded: CIImage?
        if let image = semanticScene.insertedImage {
            decoded = ImageMediaFrameCache.shared.frame(at: assetURL(image.sourcePath), time: image.localTime)
        } else if isMotionClock {
            // Don't wait for a black video sample before starting WebKit.
            // The pending-motion check below holds the previous drawable.
            decoded = motionBacking
        } else if let renderTick, let screenOutput {
            decoded = decodedFrame(
                output: screenOutput,
                itemTime: renderTick.itemTime,
                preferredTransform: renderTick.sourceFrame?.screenTransform ?? .identity,
                allowCachedFrame: screenFrame != nil && screenFrameGeneration == renderTick.mediaGeneration
                    && screenFrameSegmentID == currentScreenSlice?.segmentID,
                validSlice: currentScreenSlice
            )
        } else {
            decoded = nil
        }
        if let decoded {
            if screenFrame !== decoded {
                contentRevision &+= 1
                diagnosticScreenRevision &+= 1
            }
            screenFrame = decoded
            screenFrameSegmentID = currentScreenSlice?.segmentID
            screenFrameSourceID = currentScreenSlice?.sourceID
            screenFrameIsInserted = semanticScene.insertedImage != nil || currentScreenSlice?.media != nil
            screenFrameCrop = renderPlan.scene.screen.sourceCrop
            screenFrameGeneration = renderTick?.mediaGeneration
        }
        if renderTick?.cameraIsAvailable == true, renderTick?.sourceFrame?.usesPrimaryFrameForCamera != true,
           let renderTick,
           let cameraOutput,
           let decoded = decodedFrame(
               output: cameraOutput,
               itemTime: renderTick.itemTime,
               preferredTransform: renderTick.sourceFrame?.cameraTransform ?? .identity,
               allowCachedFrame: hasUsableCameraFrame(for: renderTick),
               validSlice: renderTick.sourceFrame?.cameraSlice
           ) {
            cameraFrame = decoded
            cameraFrameSourceID = renderTick.sourceFrame?.cameraSlice?.sourceID
            cameraFrameMediaGeneration = renderTick.mediaGeneration
            cameraFrameDiscontinuityID = renderTick.discontinuityID
            contentRevision &+= 1
        }
        if let renderTick,
           let videoWallpaperFrame = wallpaperVideoPlayback.copyFrame(
               at: renderTick.outputTime
           ) {
            wallpaperFrame = videoWallpaperFrame
            wallpaperVideoHasLiveFrame = true
            wallpaperRevision &+= 1
            preparedBackgroundCache.reset()
            contentRevision &+= 1
        }
        // Preserve an exact paused decode as the live-output fallback. The
        // controller intentionally releases its CIImage when playback starts;
        // retaining the CIImage here bridges that release to the decoder's
        // first resumed pixel without presenting an empty drawable.
        if usesPausedFrame, !isMotionClock, semanticScene.insertedImage == nil || decoded == nil, let pausedScreenFrame,
           pausedScreenFrameSegmentID == currentScreenSlice?.segmentID {
            screenFrame = pausedScreenFrame
            screenFrameSegmentID = pausedScreenFrameSegmentID
            screenFrameSourceID = pausedScreenFrameSourceID
            screenFrameIsInserted = pausedScreenFrameIsInserted
            screenFrameCrop = pausedScreenFrameCrop
            screenFrameGeneration = renderTick?.mediaGeneration
        }
        // Keep the last presented drawable across source/crop/media-generation
        // boundaries until the new slice owns a frame so we never flash a wrong
        // recording or crop. Across same-source cuts during live playback, keep
        // rendering at 60 Hz with the last decoded frame of that same recording
        // while AVFoundation decodes the new GOP keyframe, so cursor bridges,
        // zoom, 3D motion and subtitles never freeze at cut seams.
        let canHoldSameSourceFrameDuringPlayback = playbackSource != nil
            && screenFrame != nil
            && screenFrameGeneration == renderTick?.mediaGeneration
            && !screenFrameIsInserted
            && currentScreenSlice != nil
            && currentScreenSlice?.media == nil
            && screenFrameSourceID == currentScreenSlice?.sourceID
            && (screenFrameCrop == nil || screenFrameCrop == renderPlan.scene.screen.sourceCrop)
        if let renderTick,
           !canHoldSameSourceFrameDuringPlayback,
           screenFrameSegmentID != currentScreenSlice?.segmentID
            || screenFrameGeneration != renderTick.mediaGeneration {
            if playbackSource == nil { retryStationaryFrame(revision: activeRevision, epoch: activeEpoch) }
            return
        }
        var screen = screenFrame
        if suppressScreenContent, let current = screen {
            // 屏幕素材拖动抑制：几何不变但内容透明，由 SwiftUI 覆盖层即时绘制。
            screen = CIImage(color: .clear).cropped(to: current.extent)
        }
        guard let screen else {
            // Do not fall back to the retired SwiftUI layer compositor.
            // A precise paused frame or the first video-output frame will
            // populate this surface as soon as AVFoundation makes it ready.
            if playbackSource == nil { retryStationaryFrame(revision: activeRevision, epoch: activeEpoch) }
            return
        }
        let cameraResource: CIImage? = {
            guard !suppressCameraContent else { return nil }
            guard let renderTick, renderTick.cameraIsAvailable else { return nil }
            if renderTick.sourceFrame?.usesPrimaryFrameForCamera == true, let frame = screenFrame {
                return renderTick.sourceFrame?.cameraContentCrop.map { CameraLetterboxAnalysis.cropped(frame, to: $0) } ?? frame
            }
            let currentSourceID = renderTick.sourceFrame?.cameraSlice?.sourceID
            if usesPausedFrame, let pausedCameraFrame, pausedCameraFrameSourceID == currentSourceID {
                cameraFrame = pausedCameraFrame
                cameraFrameSourceID = currentSourceID
                cameraFrameMediaGeneration = renderTick.mediaGeneration
                cameraFrameDiscontinuityID = renderTick.discontinuityID
            }
            let frame = hasUsableCameraFrame(for: renderTick) ? cameraFrame : nil
            guard let frame, let cameraContentCrop = renderTick.sourceFrame?.cameraContentCrop else { return frame }
            return CameraLetterboxAnalysis.cropped(frame, to: cameraContentCrop)
        }()
        let cameraIsPrimaryPicture = !semanticScene.layerOrder.contains(.screen)
        if cameraIsPrimaryPicture, renderTick?.cameraIsAvailable == true, semanticScene.camera == nil {
            // The transport can finish preparing before the view receives
            // the camera geometry. Its next configuration supplies the scene.
            return
        }
        if !suppressCameraContent, let renderTick, renderTick.cameraIsAvailable,
           (semanticScene.camera?.opacity ?? 0) > 0, cameraResource == nil {
            if cameraContinuity.shouldHoldMissingCamera(
                epoch: .init(mediaGeneration: renderTick.mediaGeneration,
                             discontinuityID: renderTick.discontinuityID, isPlaying: playbackSource != nil),
                source: renderTick.sourceFrame?.cameraSlice?.sourceID,
                required: cameraIsPrimaryPicture || semanticScene.animations.contains(where: \.hostsCamera),
                awaitingDecode: awaitingCameraFrame, canRetry: isPointerPreview || pausedRetryAttempt < 5,
                now: CACurrentMediaTime()
            ) {
                if playbackSource == nil {
                    retryStationaryFrame(revision: activeRevision, epoch: activeEpoch)
                }
                return
            }
        } else {
            cameraContinuity = .init()
        }
        // Start the asynchronous resources on the first seek update. A
        // stationary drawable is only needed when they can actually render.
        if let timing = currentDiagnosticFrame {
            timing.owner.screen(timing, revision: diagnosticScreenRevision)
        }
        let animations = motionResources(for: semanticScene)
        let videos = videoResources(for: semanticScene)
        // Keep the last complete drawable while the incoming video's first frame decodes.
        guard !animations.pending, !videos.pending else { return }
        guard let drawable = currentDrawable else {
            displayDriver.requestFrame()
            return
        }
        var resources = SharedFrameRenderResources(
            screen: screen,
            camera: cameraResource,
            wallpaper: wallpaperFrame,
            cursor: cursorFrame,
            stickers: stickerFrames,
            animations: animations.images,
            preparedBackground: preparedBackgroundCache.image(
                scene: semanticScene.background,
                canvasSize: semanticScene.canvasSize,
                wallpaperSource: wallpaperFrame,
                wallpaperRevision: wallpaperRevision
            )
        )
        let beautyTime = renderTick?.sourceFrame?.cameraSlice?.sourceTime(atOutputTime: semanticScene.time) ?? semanticScene.time
        resources.cameraBeauty = CameraBeautyFrame(tracker: cameraBeautyTracker, time: beautyTime,
            sourceID: renderTick?.sourceFrame?.cameraSlice?.sourceID,
            mediaGeneration: renderTick?.mediaGeneration ?? 0, discontinuityID: renderTick?.discontinuityID ?? 0)
        resources.videos = videos.images
        resources.opaqueVideos = videos.opaque
        resources.opaqueAnimations = animations.opaque
        var stickerSamples: [UUID: String] = [:]
        for sticker in semanticScene.stickers {
            if let sample = ImageMediaFrameCache.shared.sample(
                at: assetURL(sticker.relativePath), time: sticker.sourceTime
            ) {
                resources.timedStickers[sticker.id] = sample.image
                stickerSamples[sticker.id] = sample.key
            }
        }
        resources.insertedMotion = animations.inserted
        resources.insertedImage = semanticScene.insertedImage != nil && !suppressScreenContent ? screen : nil
        let signature = PreviewVisualSignature(
            plan: renderPlan,
            contentRevision: contentRevision,
            backingScale: backingScale,
            destinationPixelSize: destinationPixelSize,
            colorContract: semanticScene.color,
            insertedImageFrame: resources.insertedImage,
            stickerSamples: stickerSamples,
            suppressCamera: suppressCameraContent
        )
        guard signature != lastSubmittedSignature
            || (usesPausedFrame && effectPrewarmPlans != lastSubmittedPrewarmPlans)
        else { return }
        resources.preparedStickers = stickerLayerCache.layers(for: renderPlan.scene, resources: resources)
        let pass = usesPausedFrame ? nil : playbackSource?.preparation
        let picture = pass?.sample(at: semanticScene.time, raster: semanticScene.canvasSize,
            slice: renderTick?.sourceFrame?.screenSlice, cueID: semanticScene.subtitle?.cueID,
            color: semanticScene.color, canShare: !isPointerPreview && !suppressScreenContent
                && !suppressCameraContent && liveMotionDrag == nil && PlaybackPreparation.canShare(semanticScene))
        let job = PreviewRenderJob(
            generation: activeRevision,
            drawable: drawable,
            presentationEpochID: activeEpoch,
            diagnostics: currentDiagnosticFrame?.enqueued(),
            plan: renderPlan,
            effectPrewarmPlans: usesPausedFrame ? effectPrewarmPlans : [],
            resources: resources,
            canvasSize: semanticScene.canvasSize,
            destinationPixelSize: destinationPixelSize,
            colorProfile: colorProfile,
            colorContract: semanticScene.color,
            metalLayer: previewLayer,
            isPausedFrame: usesPausedFrame,
            includesCamera: !suppressCameraContent && ((semanticScene.camera?.opacity ?? 0) <= 0.001 || resources.camera != nil),
            includesScreen: !suppressScreenContent
                && (semanticScene.insertedMotion == nil || resources.insertedMotion != nil)
                && (semanticScene.insertedImage == nil || resources.insertedImage != nil),
            playbackLoad: pass?.load,
            preparedPicture: picture
        )
        let submitted = submit(job)
        // A paused aspect change can receive two identical final layouts while
        // the first is encoding. Only a committed present may suppress the next
        // layout. Otherwise the last landscape drawable stays in portrait bounds.
        switch submitted {
        case .submitted:
            lastSubmittedSignature = signature
            lastSubmittedPrewarmPlans = effectPrewarmPlans
        case .superseded:
            break
        case .retry:
            retryStationaryFrame(revision: job.generation, epoch: job.presentationEpochID)
        }
    }

    // The test for skipping an output read must match the test for presenting
    // its cached pixel. Initial seek can already have consumed "new" status.
    private func hasUsableCameraFrame(for tick: EditorPlaybackRenderTick) -> Bool {
        cameraFrame != nil && cameraFrameSourceID == tick.sourceFrame?.cameraSlice?.sourceID &&
            PreviewCameraFrameContinuityPolicy.canUseCachedFrame(
                cachedMediaGeneration: cameraFrameMediaGeneration,
                cachedDiscontinuityID: cameraFrameDiscontinuityID,
                currentMediaGeneration: tick.mediaGeneration,
                currentDiscontinuityID: tick.discontinuityID,
                presentationIsPaused: !tick.isPlaying)
    }

    private func decodedFrame(
        output: AVPlayerItemVideoOutput,
        itemTime: CMTime,
        preferredTransform: CGAffineTransform,
        allowCachedFrame: Bool,
        validSlice: TimelineMediaSlice?
    ) -> CIImage? {
        // CanvasPreview evaluates FrameScene from this exact controller tick.
        // The surface must never resample either transport clock independently.
        guard itemTime.isNumeric else { return nil }
        guard output.hasNewPixelBuffer(forItemTime: itemTime) || !allowCachedFrame else {
            return nil
        }
        var displayTime = CMTime.invalid
        guard let pixelBuffer = output.copyPixelBuffer(
            forItemTime: itemTime,
            itemTimeForDisplay: &displayTime
        ) else { return nil }
        if let validSlice, displayTime.isNumeric, !validSlice.containsCompositionTime(displayTime) { return nil }
#if DEBUG
        if output === cameraOutput { onCameraSample?(itemTime.seconds, displayTime.seconds, pixelBuffer) }
#endif
        return SharedPreviewFramePipeline.orientedFrame(
            CIImage(cvPixelBuffer: pixelBuffer),
            preferredTransform: preferredTransform
        )
    }


}

extension SharedPreviewEngine {
    private struct MotionResources {
        var opaque = Set<UUID>()
        var images: [UUID: CIImage] = [:]
        var inserted: CIImage?
        var pending = false
    }

    private func resetMotionLookahead() {
        motionExit?.task?.cancel()
        motionExit = nil
        motionLookahead?.cancel()
        motionLookahead = nil
        lookaheadID &+= 1
        upcomingMotions.removeAll()
        warmingTargets.removeAll()
        lastMotionWarmTime = -.infinity
    }

    /// The provider captures an immutable evaluation snapshot. Do not spend
    /// a display deadline evaluating up to three unrelated future scenes.
    private func scheduleMotionLookahead(at time: TimeInterval, excluding live: Set<MotionElementTarget>,
                                         lookup: PreviewMotionLookup) {
        guard time < lastMotionWarmTime || time - lastMotionWarmTime >= 0.25 else { return }
        if time < lastMotionWarmTime { resetMotionLookahead() }
        guard motionLookahead == nil else { return }
        lastMotionWarmTime = time
        let starts = PreviewMotionLookup.nextStarts(motionStarts, at: time)
        guard !starts.isEmpty, let provider = playbackFrameProvider else {
            upcomingMotions.removeAll()
            return
        }
        let generation = renderTick?.mediaGeneration ?? 0
        let discontinuity = renderTick?.discontinuityID ?? 0
        let token = lookaheadID
        let epoch = activeEpoch
        motionLookahead = Task.detached(priority: .utility) { [weak self, renderQueue] in
            let future = lookup.upcoming(starts, excluding: live, mediaGeneration: generation,
                                         discontinuityID: discontinuity, provider: provider)
            guard !Task.isCancelled else { return }
            renderQueue.async { [weak self] in
                guard let self, self.lookaheadID == token else { return }
                self.motionLookahead = nil
                guard self.presentationEpochID == epoch, !self.presentationIsSuspended,
                      let current = self.semanticScene else { return }
                self.upcomingMotions = future
                self.warmingTargets.removeAll(keepingCapacity: true)
                // Playing clients apply the budget on the next tick. A paused
                // preview has no tick and needs no redraw to start warming.
                if self.playbackSource == nil { _ = self.motionResources(for: current) }
            }
        }
    }

    private func motionResources(for scene: FrameScene) -> MotionResources {
        let lookup = PreviewMotionLookup(surfaceWidth: bounds.width > 1 ? bounds.width * backingScale : 0)
        let inputs = lookup.inputs(for: scene, segmentID: renderTick?.sourceFrame?.screenSlice?.segmentID)
        let live = liveMotionDrag == nil ? PreviewMotionInput.sharingSamples(inputs) : inputs
        let time = scene.time
        let liveIDs = Set(inputs.map(\.target))
        if isPointerPreview {
            if motionLookahead != nil || !upcomingMotions.isEmpty { resetMotionLookahead() }
        } else {
            scheduleMotionLookahead(at: time, excluding: liveIDs, lookup: lookup)
        }
        let upcoming = upcomingMotions.compactMap { item in
            item.start > time && !liveIDs.contains(item.input.target) ? item.input : nil
        }
        var output = MotionResources()
        if live.isEmpty && upcoming.isEmpty && motionBuffers.isEmpty { return output }
        // FrameSceneEvaluator orders overlays back to front. A coalesced
        // sample may also feed a higher layer, so never prune those groups.
        let prioritizeFront = playbackSource != nil && liveMotionDrag == nil && scene.animations.count > 1
            && live.count == inputs.count
            && zip(scene.animations, scene.animations.dropFirst()).allSatisfy { $0.layerIndex <= $1.layerIndex }
        let ordered = prioritizeFront ? Array(live.reversed()) : live
        let demands = ordered.map { input in
            var demand = input.demand
            if playbackSource != nil, live.count > 1 {
                demand.measuredBytes = motionBuffers[input.target]?.measuredBytes(for: input.size)
            }
            return demand
        }
        let budgets = PreviewMotionBudget.allocate(live: demands, upcoming: upcoming.map(\.demand),
                                                   pointerPreview: isPointerPreview)
        parkedMotionTargets.removeAll { budgets[$0.target] != nil }
        for target in Array(motionBuffers.keys) where budgets[target] == nil {
            parkMotion(target)
        }
        // Give only the front layer extra lookahead. With no live motion,
        // use the same allowance to get a head start on the next cut.
        let previousTarget = preparedMotionTarget
        preparedMotionTarget = nil
        if !isPointerPreview, !presentationIsSuspended, liveMotionDrag == nil,
           let candidate = live.last ?? upcoming.first,
           PreviewMotionBudget.canPrefetch(thermalState: ProcessInfo.processInfo.thermalState,
                                           lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) {
            preparedMotionTarget = candidate.target
        }
        var covered = false
        for input in ordered {
            guard let budget = budgets[input.target] else { continue }
            if covered, case .overlay = input.target {
                if motionBuffers[input.target]?.needsCoveredRefresh(at: input.time, epoch: activeEpoch) != false {
                    _ = sampleMotion(input, budget: input.demand.bytes, prewarming: false)
                }
                continue
            }
            let sample = sampleMotion(input, budget: liveMotionDrag?.target == input.target ? input.demand.bytes : budget,
                                      prewarming: false)
            if let timing = currentDiagnosticFrame, playbackSource != nil {
                timing.owner.motion(timing, target: input.target, sample: sample, width: Int(input.size.width))
            }
            output.pending = output.pending || sample.pending
            switch input.target {
            case .overlay(let id):
                // A known-empty sample is ready. Skip the transparent layer
                // and its copies, while still advancing the playback clock.
                if sample.prepared?.rasterBytes == 0 { continue }
                output.images[id] = sample.image
                if sample.prepared?.opaque == true {
                    output.opaque.insert(id)
                    if prioritizeFront, let image = sample.image, image.extent.width > 0, image.extent.height > 0,
                       let animation = scene.animations.first(where: { $0.id == id }) {
                        let canvas = CGRect(x: 0, y: 0, width: scene.canvasSize.width, height: scene.canvasSize.height)
                        let placed = SharedFrameRenderer.placedAnimation(image, animation: animation, canvasRect: canvas)
                        covered = SharedFrameRenderer.coversCanvas(animation, placed: placed.extent, canvas: canvas)
                    }
                }
                for copy in input.sharedOverlays {
                    output.images[copy] = sample.image
                    if sample.prepared?.opaque == true { output.opaque.insert(copy) }
                }
            case .mainTrack: output.inserted = sample.image
            }
        }
        var warmed = Set<MotionElementTarget>()
        for input in upcoming {
            guard let budget = budgets[input.target] else { continue }
            warmed.insert(input.target)
            if !warmingTargets.contains(input.target) || previousTarget != preparedMotionTarget {
                _ = sampleMotion(input, budget: budget, prewarming: true)
            }
        }
        warmingTargets = warmed
        return output
    }

    private func sampleMotion(_ input: PreviewMotionInput, budget: Int,
                              prewarming: Bool) -> PreviewMotionFrames.Sample {
        let run = input.target == preparedMotionTarget ? PreviewMotionRun(
            end: motionEnds[input.target], playing: playbackSource != nil, rate: input.playbackRate) : nil
        let buffer = motionBuffers[input.target] ?? makeMotionBuffer()
        motionBuffers[input.target] = buffer
        let edits = applyingLiveDrag(input.edits, for: input.target)
        return buffer.sample(path: assetURL(input.path).path,
            properties: input.properties, edits: edits, time: input.time, size: input.size,
            memoryBudget: budget, exact: playbackSource == nil,
            playbackEpoch: playbackSource == nil || prewarming ? nil : activeEpoch,
            prewarming: prewarming, run: run
        ) { [weak self] in
            self?.resourceDidChange()
        }
    }

    private func retainVideoResources(_ live: Set<UUID>) {
        guard videoScope.update(live) else { return }
        videoSlots.retain(live)
        videoFrames = videoFrames.filter { live.contains($0.key) }
        for id in videoRequests.keys where !live.contains(id) {
            videoRequests.removeValue(forKey: id)?.task.cancel()
        }
        Task { [videoDecoder, videoScope] in await videoDecoder.apply(videoScope) }
    }

    /// Ready resources share the display link during playback. While stopped,
    /// fold simultaneous decoder and WebKit replies into one mailbox update.
    private func resourceDidChange() {
        contentRevision &+= 1
        if playbackSource == nil && !presentationIsSuspended { redraw() }
    }

    /// Overlay video frames available now; stale ones are requested and the
    /// surface redraws when they land.
    func videoResources(for scene: FrameScene) -> (images: [UUID: CIImage], opaque: Set<UUID>, pending: Bool) {
        // Only fill slots left by visible layers. When two videos enter at
        // the same cut, preparing just one still stalls the whole composition.
        var retained = Set(scene.videos.map(\.id))
        var upcoming: [FrameVideoScene] = []
        let spare = PreviewVideoSlots.limit - retained.count
        if playbackSource != nil, !isPointerPreview, spare > 0, let overlayIndex {
            upcoming = overlayIndex.nextVideos(after: scene.time, within: 0.65, limit: spare)
                .filter { retained.insert($0.id).inserted }
        }
        retainVideoResources(retained)
        var opaque: Set<UUID> = []
        var images: [UUID: CIImage] = [:]
        var pending = false
        var needed: [(id: UUID, path: String, step: Double)] = []
        for video in scene.videos {
            let id = video.id, path = assetURL(video.sourcePath).path
            let step = video.sourceTime
            let cached = videoFrames[id].flatMap { $0.path == path ? $0 : nil }
            images[id] = cached?.image
            if cached?.opaque == true { opaque.insert(id) }
            // Keep one job per clip. On a scrub, stop a stale seek before
            // spinning up another reader. The completion below re-evaluates
            // the latest scene, coalescing all intervening pointer events.
            if let request = videoRequests[id], request.path == path,
               usesPausedFrame, request.time != step {
                request.task.cancel()
            }
            guard cached?.time != step else { continue }
            pending = pending || cached == nil || usesPausedFrame
            if let request = videoRequests[id] {
                if request.path != path { request.task.cancel() }
                continue
            }
            needed.append((id, path, step))
        }
        var admitted = videoSlots.admit(needed.map(\.id), running: videoRequests.count)
        for next in upcoming where videoRequests[next.id] == nil {
            guard admitted.count + videoRequests.count < PreviewVideoSlots.limit else { break }
            let path = assetURL(next.sourcePath).path
            let cached = videoFrames[next.id]
            if cached?.path != path || cached?.time != next.sourceTime {
                // A backwards jump into the lead-in cannot reuse an image
                // from the middle of this clip as its first frame.
                videoFrames[next.id] = nil
                needed.append((next.id, path, next.sourceTime))
                admitted.insert(next.id)
            }
        }
        for (id, path, step) in needed where admitted.contains(id) {
            let token = UUID()
            let priority: TaskPriority = upcoming.contains { $0.id == id } ? .utility : .userInitiated
            let task = Task.detached(priority: priority) { [weak self, videoDecoder, videoScope] in
                let decoded = await videoDecoder.previewFrame(clip: id, path: path, at: step, scope: videoScope)
                self?.renderQueue.async { [weak self] in
                    guard let self, self.videoRequests[id]?.token == token else { return }
                    let cancelled = self.videoRequests.removeValue(forKey: id)?.task.isCancelled == true
                    if !cancelled {
                        let previous = self.videoFrames[id]
                        let fallback = previous?.path == path ? previous : nil
                        self.videoFrames[id] = (path, step, decoded?.0 ?? fallback?.image,
                                                decoded?.1 ?? fallback?.opaque ?? false)
                    }
                    // A freed slot also lets the latest paused seek start.
                    self.resourceDidChange()
                }
            }
            videoRequests[id] = (path, step, token, task)
        }
        return (images, opaque, pending)
    }
}

extension SharedPreviewEngine {
    /// WindowServer keeps the most recently presented drawable as the window's
    /// visual backing even after AppKit dismantles the layer. Replace that
    /// front buffer with a transparent 2×2 surface first, so the retained
    /// snapshot costs kilobytes instead of one 53 MB 5K IOSurface.
    func presentTinyRetirementDrawable(
        _ request: PreviewLayerRetirementRequest,
        drawable: any CAMetalDrawable
    ) {
        guard request.generation == previewRetirementGeneration,
              let previewLayer = request.layer else { return }
        guard let device = previewLayer.device else {
            finishTinyRetirementDrawable(request)
            return
        }
        if queueCommandQueue == nil {
            queueCommandQueue = device.makeCommandQueue()
        }
        guard drawable.layer === previewLayer,
              let commandQueue = queueCommandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            finishTinyRetirementDrawable(request)
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: 0,
            green: 0,
            blue: 0,
            alpha: 0
        )
        guard let encoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: pass
        ) else {
            finishTinyRetirementDrawable(request)
            return
        }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { [weak self, request] _ in
            self?.finishTinyRetirementDrawable(request)
        }
        commandBuffer.commit()
    }

    func finishTinyRetirementDrawable(_ request: PreviewLayerRetirementRequest) {
        onRetired?(request)
    }
}
