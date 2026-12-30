import AppKit
import AVFoundation
import Combine
import CoreImage
import Observation
import os
import QuartzCore
import RecorderCore

enum EditorPlaybackLifecycle: Equatable {
    case empty
    case preparing
    case ready(generation: UInt64)
    case failed(String)
}

private struct EditorCameraSyncAuditionRequest: Equatable {
    let id: UUID
    let outputTime: TimeInterval
    let previousPlaybackTimingRevision: UInt64
}

/// Stable AVFoundation endpoints for one prepared media generation. The render
/// surface may pull pixels from these outputs, but it never owns or reads the
/// players that drive them.
struct EditorPlaybackMediaEndpoints {
    static let pixelBufferAttributes: [String: any Sendable] = [
        // Keep decoded H.264 frames in the hardware-native NV12 format.
        // Core Image consumes this directly; asking AVPlayer for BGRA
        // inserted a full-frame YCbCr conversion and 2.67x memory traffic
        // before every preview composition.
        kCVPixelBufferPixelFormatTypeKey as String:
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    let generation: UInt64
    let screenOutput: AVPlayerItemVideoOutput
    let cameraOutput: AVPlayerItemVideoOutput?
}

/// One immutable display-refresh sample. Scene evaluation and video-output
/// lookup consume this exact value so geometry and pixels cannot independently
/// sample the master player clock.
struct EditorPlaybackRenderTick: Equatable, Sendable {
    let mediaGeneration: UInt64
    let discontinuityID: UInt64
    let outputTime: TimeInterval
    let itemTime: CMTime
    let cameraIsAvailable: Bool
    let isPlaying: Bool
    var sourceFrame: EditorPlaybackSourceFrame? = nil
}

struct EditorPlaybackClockPolicy {
    /// A playhead can rest at the inclusive duration, but source slices are
    /// half-open and their boundary tolerance exceeds a Double's nextDown.
    static func frameLookupTime(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let end = max(duration - min(0.000_001, max(duration, 0) / 2), 0)
        return min(max(time.isFinite ? time : 0, 0), end)
    }

    static func clampedTime(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        return min(max(time, 0), max(duration, 0))
    }

    static func playbackTime(playerTime: TimeInterval, rate: Double,
                             displayTime: TimeInterval? = nil, duration: TimeInterval,
                             maximumLead: TimeInterval = 1.0 / 30.0) -> TimeInterval? {
        guard rate.isFinite, rate > 0, playerTime.isFinite else { return nil }
        // A seek can retire the output's host-time mapping. Only a short lead
        // over the audio timebase is a valid presentation prediction.
        // A scheduled start can be in preroll now, yet already due on
        // the display link's next drawable. Do not lose that first frame.
        if let displayTime, displayTime.isFinite, displayTime >= 0,
           displayTime >= playerTime, displayTime - playerTime <= maximumLead {
            return clampedTime(displayTime, duration: duration)
        }
        guard playerTime >= 0 else { return nil }
        return clampedTime(playerTime, duration: duration)
    }

}

struct EditorScrubSeekCoalescer: Equatable {
    private(set) var pendingTarget: TimeInterval?

    mutating func update(_ target: TimeInterval) {
        pendingTarget = target
    }

    mutating func takePending() -> TimeInterval? {
        defer { pendingTarget = nil }
        return pendingTarget
    }

    mutating func cancel() {
        pendingTarget = nil
    }
}

enum EditorCameraSyncAction: Equatable {
    case pauseAndHide
    case waitForPendingSeek
    case seek(TimeInterval, tolerance: TimeInterval)
    case matchRate(Float)
    case none
}

struct EditorCameraSyncPolicy {
    static func action(
        outputTime: TimeInterval,
        isAvailable: Bool,
        cameraTime: TimeInterval,
        masterRate: Float,
        cameraRate: Float,
        cameraFrameRate: Double,
        hasPendingSeek: Bool,
        force: Bool
    ) -> EditorCameraSyncAction {
        guard isAvailable else { return .pauseAndHide }
        guard !hasPendingSeek || force else { return .waitForPendingSeek }
        // SYNC-002: camera clocks must be judged at the camera's cadence, not
        // at the 60 FPS screen/export cadence. Project 02 has a healthy 25 FPS
        // camera stream (40 ms frames); the old 16.7 ms threshold interpreted
        // ordinary frame holds as drift and repeatedly exact-seeked the camera,
        // visibly freezing a speaking frame. Leave 1.5 camera frames for
        // cadence/jitter and only repair material drift.
        let safeCameraFrameRate = max(cameraFrameRate, 1)
        let tolerance = max(1.5 / safeCameraFrameRate, 0.040)
        if force || !cameraTime.isFinite || abs(cameraTime - outputTime) > tolerance {
            return .seek(outputTime, tolerance: tolerance / 2)
        }
        if masterRate == 0 {
            return cameraRate == 0 ? .none : .matchRate(0)
        }
        return cameraRate == masterRate ? .none : .matchRate(masterRate)
    }
}

@MainActor
protocol EditorPlaybackTransport: AnyObject {
    var item: AVPlayerItem? { get }
    var currentTimeSeconds: TimeInterval { get }
    var playbackRate: Float { get }
    var playbackClockIsAdvancing: Bool { get }
    func playTransport()
    func playTransportImmediately(atRate rate: Float)
    func playTransport(
        at itemTime: CMTime,
        hostTime: CMTime,
        rate: Float
    )
    func pauseTransport()
    func cancelPendingSeeks()
    func seek(
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    )
    /// Fills the decode/render pipeline at the paused position so the first
    /// audio samples can be heard the moment the clock starts.
    func prerollTransport(atRate rate: Float) async -> Bool
}

extension AVPlayer: EditorPlaybackTransport {
    var item: AVPlayerItem? { currentItem }
    var currentTimeSeconds: TimeInterval { currentTime().seconds }
    var playbackRate: Float { rate }
    var playbackClockIsAdvancing: Bool { timeControlStatus == .playing }

    func playTransport() {
        // The audio-bearing master starts on AVPlayer's ready clock. An
        // external host deadline can advance past audio that is not ready yet.
        automaticallyWaitsToMinimizeStalling = true
        play()
    }
    func playTransportImmediately(atRate rate: Float) { playImmediately(atRate: rate) }
    func playTransport(at itemTime: CMTime, hostTime: CMTime, rate: Float) {
        playAligned(rate, time: itemTime, host: hostTime)
    }
    func pauseTransport() {
        cancelPendingPrerolls()
        pause()
        automaticallyWaitsToMinimizeStalling = false
    }
    func cancelPendingSeeks() { currentItem?.cancelPendingSeeks() }

    func prerollTransport(atRate rate: Float) async -> Bool {
        // Explicit preroll uses a ready, paused transport. pauseTransport
        // disables automatic waiting before this request.
        guard status == .readyToPlay, currentItem?.status == .readyToPlay,
              self.rate == 0, !automaticallyWaitsToMinimizeStalling else { return false }
        return await withCheckedContinuation { continuation in
            preroll(atRate: rate) { continuation.resume(returning: $0) }
        }
    }
}

extension EditorPlaybackTransport {
    func seekTransport(
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            seek(
                to: time,
                toleranceBefore: toleranceBefore,
                toleranceAfter: toleranceAfter
            ) { continuation.resume(returning: $0) }
        }
    }
}

/// The editor's sole AVPlayer transport owner. Media analysis/composition stay
/// in EditorMediaSession; project evaluation and pixel composition stay in the
/// scene/renderer layers.
@MainActor
@Observable
final class EditorPlaybackRestingClock {
    private(set) var time: TimeInterval = 0
    func publish(_ value: TimeInterval) {
        if abs(value - time) > 0.000_5 { time = value }
    }
}

/// Canvas-only publication of scrub/hover frame arrivals.
@MainActor
@Observable
final class EditorPlaybackFrameClock {
    var revision: UInt64 = 0
    var isDecodingCamera = false
}

@MainActor
@Observable
final class EditorPlaybackController {
    let voiceover = EditorVoiceover()
    let timelinePreviews = TimelinePreviewCache()
    var playbackPreparation: PlaybackPreparation?
    typealias TransportFactory = (_ item: AVPlayerItem, _ isMuted: Bool) -> any EditorPlaybackTransport
    typealias InitialFrameProvider = @MainActor (
        _ output: AVPlayerItemVideoOutput,
        _ itemTime: CMTime,
        _ preferredTransform: CGAffineTransform
    ) async -> NSImage?
    private(set) var lifecycle: EditorPlaybackLifecycle = .empty {
        didSet { handleCameraSyncAuditionLifecycleChange() }
    }
    // 以下成员的写入放宽到模块内，仅供 EditorPlaybackScrubbing /
    // EditorPlaybackPausedFrames / EditorPlaybackHoverPreview 扩展使用。
    var isPlaying = false {
        didSet {
            if oldValue != isPlaying {
                if !isPlaying { discardRepeatHead() }
                timelineLink?.invalidate()
                timelineLink = isPlaying ? EditorTimelineClock.start(for: self) : nil
                notifyNativeTimelineObservers()
            }
            if !isPlaying { restingClock.publish(latestOutputTime) }
        }
    }
    /// The playhead while it is at rest (paused, after a seek or scrub).
    /// Controls that depend on "where the playhead is" observe this instead
    /// of the per-frame clock, so they stay current without redrawing 60×/s.
    let restingClock = EditorPlaybackRestingClock()
    private(set) var duration: TimeInterval = 0 {
        didSet {
            if oldValue != duration { notifyNativeTimelineObservers() }
        }
    }
    private(set) var endpoints: EditorPlaybackMediaEndpoints?
    /// Narrow readiness bit observed by the editor root so opening/closing
    /// status overlays react without invalidating the whole window on every
    /// paused-frame replacement.
    private(set) var hasPausedScreenFrame = false
    /// Paused screen/camera frames are consumed by the preview canvas and
    /// inspector resting previews. Keep them observable (per-property tracking
    /// in `@Observable` notifies only views that read them) and also bump
    /// `frameClock.revision` for canvas frame-change consumers.
    var pausedScreenImage: NSImage? {
        didSet {
            let hasFrame = pausedScreenImage != nil
            if hasPausedScreenFrame != hasFrame { hasPausedScreenFrame = hasFrame }
            if oldValue !== pausedScreenImage { frameClock.revision &+= 1 }
        }
    }
    var pausedCameraImage: NSImage? {
        didSet {
            if oldValue !== pausedCameraImage { frameClock.revision &+= 1 }
        }
    }
    @ObservationIgnored var pausedScreenTime: TimeInterval?
    @ObservationIgnored var pausedScreenSegmentID: UUID?
    @ObservationIgnored var pausedCameraSourceID: UUID?
    /// Scrub and hover frames land tens of times per second. Only the canvas
    /// consumes them, so they publish through `frameClock` instead of this
    /// controller, which the editor root, timeline and inspector observe.
    let frameClock = EditorPlaybackFrameClock()
    @ObservationIgnored private(set) var discontinuityID: UInt64 = 0 {
        didSet { frameClock.revision &+= 1 }
    }
    private(set) var errorMessage: String?
    /// Acknowledges that the camera-only timing composition/player has been
    /// installed. Sync audition waits for this value, not merely for the
    /// project/media-session model to publish its new anchors.
    private(set) var cameraTimingRevision: UInt64 = 0 {
        didSet { startPendingCameraSyncAuditionIfReady() }
    }
    /// Native chrome follows the transport without invalidating the SwiftUI tree.
    @ObservationIgnored var latestOutputTime: TimeInterval = 0 {
        didSet {
            if !isPlaying, !scrubIsActive { restingClock.publish(latestOutputTime) }
            if abs(oldValue - latestOutputTime) > 0.000_001 {
                // Both the display link and renderer publish the real player
                // clock. The first forward tick hands the device to AVPlayer.
                if outputWarmup.pending, isPlaying, !primarySeekIsPending, latestOutputTime > oldValue {
                    outputWarmup.cancel()
                }
                notifyNativeTimelineObservers()
            }
        }
    }
    var outputTime: TimeInterval { latestOutputTime }

    /// One clock for native controls, independent of Metal drawable availability.
    @ObservationIgnored private var timelineLink: CADisplayLink?
    private let nativeTimelineObservers = EditorPlaybackTimelineObserverHub()

    func addNativeTimelineObserver(_ observer: any EditorPlaybackTimelineObserver) {
        nativeTimelineObservers.add(observer, current: nativeTimelineSnapshot)
    }

    func removeNativeTimelineObserver(_ observer: any EditorPlaybackTimelineObserver) {
        nativeTimelineObservers.remove(observer)
    }

    private var allowsTimelineViewportReveal = true

    private var nativeTimelineSnapshot: EditorPlaybackTimelineSnapshot {
        EditorPlaybackTimelineSnapshot(
            outputTime: latestOutputTime,
            duration: duration,
            isPlaying: isPlaying,
            isSeeking: primarySeekIsPending,
            allowsViewportReveal: allowsTimelineViewportReveal
        )
    }

    private func notifyNativeTimelineObservers() {
        nativeTimelineObservers.publish(nativeTimelineSnapshot)
    }

    // 以下传输与令牌成员的读写放宽到模块内，仅供给
    // `EditorPlaybackHoverPreview.swift` 扩展使用；其他代码不得触碰。
    /// Review choices live for the editor session and stay out of authored
    /// retiming, the audio mix and cached renders. Linked players follow the
    /// master's effective clock, including stalls and mid-play speed changes.
    enum ReviewSpeed: Int, CaseIterable {
        case half = 50, threeQuarters = 75, normal = 100, brisk = 125, fast = 150, twice = 200
        var rate: Float { Float(rawValue) / 100 }
        var label: String { String(format: "%g×", Double(rawValue) / 100) }
    }
    private(set) var reviewSpeed = ReviewSpeed.normal
    var repeatsPreview = false {
        didSet { if !repeatsPreview { discardRepeatHead() } }
    }
    @ObservationIgnored private var repeatHead: PreviewRepeatHead?
    @ObservationIgnored private var finishingPlayer: AVPlayer?

    func setReviewSpeed(_ speed: ReviewSpeed) {
        guard speed != reviewSpeed else { return }
        discardRepeatHead()
        reviewSpeed = speed
        guard let player = primaryPlayer as? AVPlayer else { return }
        player.defaultRate = speed.rate
        if isPlaying, !primarySeekIsPending, player.rate > 0 {
            player.rate = speed.rate
            synchronizeCamera(to: latestOutputTime)
        } else if !isPlaying {
            scheduleIdlePreroll()
        }
    }

    /// Listening level belongs to the player, never to the saved mix or export.
    /// A replaced composition inherits it even after a trim or an undo.
    @ObservationIgnored private(set) var monitorLevel: Float = 1

    func setMonitorLevel(_ value: Float) {
        let level = value.isFinite ? min(max(value, 0), 1) : 1
        guard monitorLevel != level else { return }
        monitorLevel = level
        MediaAudition.shared.effect.updateMonitor(self)
        (primaryPlayer as? AVPlayer)?.volume = level
        repeatHead?.main.player.volume = level
        finishingPlayer?.volume = level
    }

    private(set) var primaryPlayer: (any EditorPlaybackTransport)?
    private(set) var cameraPlayer: (any EditorPlaybackTransport)?
    private(set) var preparedMedia: EditorPreparedMedia?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    @ObservationIgnored private var idlePreroll: Task<Void, Never>?
    @ObservationIgnored private var pauseAlignment: UInt64?
    // Replay and opening previews first seek with the transports paused.
    // Only the matching seek may start them, unless the user cancels first.
    @ObservationIgnored private var resumeSeekToken: UInt64?
    private var playingOrStarting: Bool { isPlaying || resumeSeekToken == seekToken }
    @ObservationIgnored let outputWarmup = PreviewOutputWarmup()
    private var installedTimelineAudio: PreparedTimelineAudio?
    @ObservationIgnored private var mixRevision: UInt64 = 0
    private var installedAudio = AudioStyle()
    private var installedAudioOverrides: [UUID: PrimarySegmentAudioOverrides] = [:]
    private var installedExternalClips: [AudioClip]?
    private var installedSpeech: [OverlayTiming]?
    private var installToken: UInt64 = 0
    @ObservationIgnored var seekToken: UInt64 = 0
    @ObservationIgnored var playbackStartToken: UInt64 = 0
    @ObservationIgnored var cameraSeekToken: UInt64 = 0
    private var pendingCameraSyncAudition: EditorCameraSyncAuditionRequest?
    private var cameraSyncAuditionTask: Task<Void, Never>?
    private var activeCameraSyncAuditionID: UUID?

    var cameraSyncAuditionIsActive: Bool {
        pendingCameraSyncAudition != nil || activeCameraSyncAuditionID != nil
    }
    @ObservationIgnored var cameraSeekIsPending = false
    @ObservationIgnored private var lastCameraAvailability = false
    @ObservationIgnored var pausedFrameTask: Task<Void, Never>?
    @ObservationIgnored var pausedFrameDecodeToken: UInt64 = 0
    @ObservationIgnored var scrubSeekTask: Task<Void, Never>?
    @ObservationIgnored var scrubSeekCoalescer = EditorScrubSeekCoalescer()
    var scrubIsActive = false
    @ObservationIgnored var scrubSeekGeneration: UInt64 = 0
    @ObservationIgnored var scrubPreviewTime: TimeInterval?
    /// EDT-030 悬浮预览轴：暂停时指针扫过时间线，画布实时显示所指帧，但
    /// 逻辑时钟（`latestOutputTime`、播放头、时间码、总览）保持不动；只有
    /// 传输层被物理 seek 到所指帧。悬浮结束时传输层回到播放头，下一次播
    /// 放、精确暂停帧和导出位置都不被悬浮污染。
    /// 机器实现拆在 `EditorPlaybackHoverPreview.swift` 扩展（架构行数预算）；
    /// 存储属性只能留在主声明里，访问级别随之放宽到模块内，但仍只允许该
    /// 扩展写入。
    @ObservationIgnored var hoverPreviewTime: TimeInterval? {
        didSet { if oldValue != hoverPreviewTime { frameClock.revision &+= 1 } }
    }
    @ObservationIgnored var hoverSeekTask: Task<Void, Never>?
    @ObservationIgnored var hoverSeekCoalescer = EditorScrubSeekCoalescer()
    @ObservationIgnored var hoverSeekGeneration: UInt64 = 0
    @ObservationIgnored var hoverSeekInFlightCount = 0
    /// Must remain observable (and bump `frameClock`): `previewPlaybackSource`
    /// returns `nil` while a seek is pending, so clearing this flag after an
    /// async seek-before-play is what hands the live `CMTimebase` to Metal.
    var primarySeekIsPending = false {
        didSet {
            if oldValue != primarySeekIsPending {
                if primarySeekIsPending { discardRepeatHead() }
                frameClock.revision &+= 1
            }
        }
    }
    /// Every AVAssetImageGenerator backing `pausedFrameTask`. A camera project
    /// owns both a screen and camera generator; cancelling only one leaves the
    /// other decoding a retired seek in the background.
    @ObservationIgnored var pausedFrameRequests: [PausedPreviewFrameRequest] = []
    private(set) var frameRate = 60
    /// Each recording's own capture rate, so an exact paused frame lands on
    /// the grid of the source under the playhead, not the primary recording's.
    private(set) var frameRatesBySource: [UUID: Int] = [:]
    private var deferredPlaybackIntent = false {
        didSet { if !deferredPlaybackIntent { queuedPlaybackEdit = nil } }
    }
    @ObservationIgnored private var queuedPlaybackEdit: SourceSequence?
    private let transportFactory: TransportFactory
    private let audioSourceCache: AudioSourceCache
    private let suppliedInitialFrameProvider: InitialFrameProvider?
    @ObservationIgnored private lazy var initialFrameColorProfile = try? CoreImageFrameColorProfile(
        contract: .sdrDesktop
    )
    /// One raster context per editor, shared by every media-generation handoff.
    /// EditorView owns this controller as a State, so closing the editor
    /// still releases the context instead of creating an app-lifetime cache.
    @ObservationIgnored private lazy var initialFrameContext: CIContext = initialFrameColorProfile?
        .makeContext(cacheIntermediates: false)
        ?? CIContext(options: [.cacheIntermediates: false])

    init(
        transportFactory: @escaping TransportFactory = { item, isMuted in
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = false
            player.isMuted = isMuted
            player.actionAtItemEnd = .pause
            return player
        },
        initialFrameProvider: InitialFrameProvider? = nil,
        audioSourceCache: AudioSourceCache = .shared
    ) {
        self.transportFactory = transportFactory
        suppliedInitialFrameProvider = initialFrameProvider
        self.audioSourceCache = audioSourceCache
    }

    /// The frame grid in force at one output time.
    func frameRate(atOutputTime time: TimeInterval) -> Int {
        guard let id = preparedMedia?.composition.frameMetadata(at: time).recordingSourceID,
              let rate = frameRatesBySource[id] else { return frameRate }
        return max(rate, 1)
    }

    var canPlay: Bool {
        guard case .ready = lifecycle else { return false }
        return primaryPlayer != nil && duration > 0
    }

    /// AVPlayer already performs each seek asynchronously. Submit both before
    /// suspending, without creating per-player MainActor tasks (crash #58).
    /// A callback can run inline or on a different queue, in either order.
    private static func seekForPlayback(
        to time: CMTime,
        primary: (any EditorPlaybackTransport)?,
        camera: (any EditorPlaybackTransport)?
    ) async -> Bool {
        guard let primary, let camera else {
            guard let player = primary ?? camera else { return true }
            return await player.seekTransport(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        return await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock(initialState: (remaining: 2, success: true))
            let finish: @Sendable (Bool) -> Void = { finished in
                let result = state.withLock { pair -> Bool? in
                    pair.success = pair.success && finished
                    pair.remaining -= 1
                    return pair.remaining == 0 ? pair.success : nil
                }
                if let result { continuation.resume(returning: result) }
            }
            primary.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: finish)
            camera.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: finish)
        }
    }

    func install(
        _ prepared: EditorPreparedMedia?,
        audio: AudioStyle,
        primarySegmentAudioOverrides: [UUID: PrimarySegmentAudioOverrides],
        externalClips: [AudioClip]? = nil,
        speech: [OverlayTiming]? = nil,
        frameRate: Int,
        frameRatesBySource: [UUID: Int] = [:],
        initialTime: TimeInterval? = nil,
        cameraTimingRevision: UInt64 = 0,
        normalizesAudioLoudness: Bool = AppPreferences.isAudioLoudnessNormalizationEnabled
    ) async {
        guard !Task.isCancelled else { return }
        installToken &+= 1
        let requestedInstall = installToken
        guard let prepared else {
            if primaryPlayer != nil {
                // This is a temporary stop for a rebuild, not a user pause.
                // A second nil installation must also keep an existing request.
                if playingOrStarting {
                    pause()
                    deferredPlaybackIntent = true
                }
                endHoverPreview(restoreTransport: false)
            } else {
                teardownTransport(resetTime: false)
            }
            lifecycle = .preparing
            return
        }
        self.frameRatesBySource = frameRatesBySource
        updateAudio(audio, primarySegmentAudioOverrides: primarySegmentAudioOverrides,
            externalClips: externalClips, speech: speech)
        let sameGeneration = endpoints?.generation == prepared.generation
            && preparedMedia?.generation == prepared.generation
            && preparedMedia?.request.editorSessionID == prepared.request.editorSessionID
        // A superseded audio rebuild leaves its previous endpoints mounted
        // for display, but paused. Returning early here would strand playback
        // in .preparing when the user quickly toggles normalization back.
        if sameGeneration, lifecycle == .ready(generation: prepared.generation),
           installedTimelineAudio?.normalized == normalizesAudioLoudness {
            if preparedMedia?.plan.camera != prepared.plan.camera
                || preparedMedia?.request.mediaManifest?.camera
                    != prepared.request.mediaManifest?.camera {
                await installCameraTimingUpdate(
                    prepared,
                    requestedInstall: requestedInstall
                )
            } else {
                preparedMedia = prepared
            }
            guard !Task.isCancelled, installToken == requestedInstall else { return }
            self.frameRate = max(frameRate, 1)
            self.cameraTimingRevision = cameraTimingRevision
            return
        }

        deferredPlaybackIntent = deferredPlaybackIntent || playingOrStarting
        // PRE-008: hold the last valid generation while the replacement items
        // seek. Clearing endpoints here made every split/delete expose the
        // renderer's black fallback until the new players became ready.
        if primaryPlayer != nil, endpoints != nil {
            playbackStartToken &+= 1
            seekToken &+= 1
            cameraSeekToken &+= 1
            cameraSeekIsPending = false
            cancelScrubScheduling()
            scrubIsActive = false
            cancelPausedFrameDecode()
            let heldTime = EditorPlaybackClockPolicy.clampedTime(
                isPlaying ? (primaryPlayer?.currentTimeSeconds ?? outputTime) : outputTime,
                duration: duration
            )
            primaryPlayer?.pauseTransport()
            cameraPlayer?.pauseTransport()
            primaryPlayer?.cancelPendingSeeks()
            cameraPlayer?.cancelPendingSeeks()
            isPlaying = false
            latestOutputTime = heldTime
        } else {
            teardownTransport(resetTime: false)
        }
        lifecycle = .preparing
        let bundle = prepared.composition
        let showsEarlyFrames = primaryPlayer == nil
        if showsEarlyFrames {
            // Decode the resting picture from originals independently of audio.
            // Playback remains gated on the complete processed sound graph.
            preparedMedia = prepared
            self.frameRate = max(frameRate, 1)
            duration = prepared.outputDuration
            latestOutputTime = EditorPlaybackClockPolicy.clampedTime(initialTime ?? outputTime, duration: duration)
            refreshPausedFrames(at: latestOutputTime)
        }
        let initialMixRevision = mixRevision
        let sound: PreviewAudioPreparation.Result
        do {
            sound = try await PreviewAudioPreparation(bundle: bundle).build(
                normalized: normalizesAudioLoudness, cachedSources: installedTimelineAudio?.sources ?? [:],
                cache: audioSourceCache, audio: installedAudio, overrides: installedAudioOverrides,
                externalClips: installedExternalClips, speech: installedSpeech)
            try Task.checkCancellation()
            guard installToken == requestedInstall else { return }
        } catch {
            guard !Task.isCancelled, installToken == requestedInstall else { return }
            deferredPlaybackIntent = false
            lifecycle = .failed(error.localizedDescription)
            errorMessage = error.localizedDescription
            return
        }
        let timelineAudio = sound.timeline
        let item = bundle.screenPlaybackItem(asset: timelineAudio.composition, frameRate: frameRate)
        item.audioMix = sound.mix
        item.audioTimePitchAlgorithm = .spectral
        // Native faders operate on source PCM; no taps or per-play rebuilds.
        let screenOutput = AVPlayerItemVideoOutput(
            pixelBufferAttributes: EditorPlaybackMediaEndpoints.pixelBufferAttributes
        )
        item.add(screenOutput)
        let player = transportFactory(item, false)

        let reusesCamera = sameGeneration && preparedMedia?.plan.camera == prepared.plan.camera
        let cameraItem = reusesCamera ? nil : bundle.cameraPlaybackItem(frameRate: frameRate)
        let cameraOutput = reusesCamera ? endpoints?.cameraOutput : cameraItem.map { item in
            let output = AVPlayerItemVideoOutput(
                pixelBufferAttributes: EditorPlaybackMediaEndpoints.pixelBufferAttributes
            )
            item.add(output)
            return output
        }
        let cameraPlayer = reusesCamera ? self.cameraPlayer : cameraItem.map { transportFactory($0, true) }
        let playbackMetadata = bundle.previewMetadata(screenSize: item.videoComposition?.renderSize,
            cameraSize: cameraPlayer?.item?.videoComposition?.renderSize)
        var pendingInitialTime = showsEarlyFrames ? nil : initialTime
        var safeTime: TimeInterval = 0
        var firstScreenImage: NSImage?
        var firstCameraImage: NSImage?
        while true {
            let requestedSeek = seekToken
            let requestedOutputTime = outputTime
            let target = EditorPlaybackClockPolicy.clampedTime(
                pendingInitialTime ?? requestedOutputTime,
                duration: prepared.outputDuration
            )
            pendingInitialTime = nil
            let initialFrameTime = CMTime(seconds: target, preferredTimescale: 60_000)
            let seeksCamera = cameraPlayer != nil && prepared.plan.camera?.contains(outputTime: target) == true
            _ = await Self.seekForPlayback(
                to: initialFrameTime, primary: player, camera: seeksCamera ? cameraPlayer : nil
            )
            guard !Task.isCancelled, installToken == requestedInstall else {
                player.pauseTransport()
                // A newer install can already be playing this shared camera.
                if !reusesCamera { cameraPlayer?.pauseTransport() }
                return
            }
            if seekToken != requestedSeek
                || abs(outputTime - requestedOutputTime) > 0.000_001 { continue }
            // Keep first-frame protection, but a seek/Q/W during this await
            // owns a newer logical playhead. Chase it instead of committing
            // the earlier target back over the user's next edit.
            let frame = playbackMetadata.frame(at: target)
            async let decodedFirstScreen = loadInitialFrame(
                screenOutput, initialFrameTime, frame.screenTransform
            )
            let cameraImage: NSImage?
            if let cameraOutput,
               prepared.plan.camera?.contains(outputTime: target) == true {
                cameraImage = await loadInitialFrame(
                    cameraOutput, initialFrameTime, frame.cameraTransform
                )
            } else {
                cameraImage = nil
            }
            let screenImage = await decodedFirstScreen
            guard !Task.isCancelled, installToken == requestedInstall else {
                player.pauseTransport()
                if !reusesCamera { cameraPlayer?.pauseTransport() }
                return
            }
            if seekToken != requestedSeek
                || abs(outputTime - requestedOutputTime) > 0.000_001 { continue }
            safeTime = target
            firstScreenImage = screenImage
            firstCameraImage = cameraImage
            break
        }

        let initialFrame = bundle.frameMetadata(at: safeTime)
        // The original-media decoder can beat AVPlayer during a cold open.
        // Keep that exact picture if the output is late. A timeline rebuild
        // must not reuse a frame from the previous composition.
        if showsEarlyFrames, firstScreenImage == nil, pausedScreenTime == safeTime,
           pausedScreenSegmentID == initialFrame.screenSlice?.segmentID {
            firstScreenImage = pausedScreenImage
        }
        // A ripple rebuild may have no camera pixel yet. Bridge only within
        // the same editor and camera asset, never into an unrelated project.
        let canBridgeCamera = preparedMedia?.request.editorSessionID == prepared.request.editorSessionID
            && pausedCameraSourceID == initialFrame.cameraSlice?.sourceID
            && preparedMedia?.request.cameraInput(for: pausedCameraSourceID) == prepared.request.cameraInput(for: pausedCameraSourceID)
            && prepared.plan.camera?.contains(outputTime: safeTime) == true
        let cameraBridge = canBridgeCamera ? pausedCameraImage : nil
        // Swap the complete transport generation in one MainActor turn. The
        // old endpoints remain renderable until this exact point.
        removeObservers()
        seekToken &+= 1
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cancelPausedFrameDecode()
        primaryPlayer?.pauseTransport()
        self.cameraPlayer?.pauseTransport()
        primaryPlayer?.cancelPendingSeeks()
        self.cameraPlayer?.cancelPendingSeeks()
        // The seek and first-frame decode can outlive a fader gesture.
        // A pending item does not receive live updates until the swap.
        if initialMixRevision != mixRevision,
           installedExternalClips.map({ prepared.request.matchesAudioPlacement($0) }) ?? true {
            item.audioMix = timelineAudio.mix(audio: installedAudio, overrides: installedAudioOverrides,
                externalClips: installedExternalClips, speech: installedSpeech)
        }
        installedTimelineAudio = timelineAudio
        primaryPlayer = player
        (player as? AVPlayer)?.volume = monitorLevel
        (player as? AVPlayer)?.defaultRate = reviewSpeed.rate
        self.cameraPlayer = cameraPlayer
        primarySeekIsPending = false
        preparedMedia = prepared
        self.frameRate = max(frameRate, 1)
        duration = prepared.outputDuration
        latestOutputTime = safeTime
        pausedScreenSegmentID = initialFrame.screenSlice?.segmentID
        pausedCameraSourceID = initialFrame.cameraSlice?.sourceID
        pausedScreenTime = safeTime
        pausedScreenImage = firstScreenImage
        pausedCameraImage = firstCameraImage ?? cameraBridge
        endpoints = EditorPlaybackMediaEndpoints(
            generation: prepared.generation,
            screenOutput: screenOutput,
            cameraOutput: cameraOutput
        )
        lifecycle = .ready(generation: prepared.generation)
        self.cameraTimingRevision = cameraTimingRevision
        errorMessage = nil
        lastCameraAvailability = cameraIsAvailable(at: safeTime)
        advanceDiscontinuity()
        installObservers(for: item)
        scheduleIdlePreroll()
        if !deferredPlaybackIntent { anticipatePlayback() }
        if deferredPlaybackIntent {
            deferredPlaybackIntent = false
            startPlaybackFromCurrentPosition()
        } else if firstScreenImage == nil
            || (prepared.plan.camera?.contains(outputTime: safeTime) == true
                && firstCameraImage == nil) {
            // An exact first pair is already installed in the normal path.
            // Do not immediately start two more full-composition decoders.
            refreshPausedFrames(at: safeTime)
        }
    }

    func updateAudio(_ audio: AudioStyle,
                     primarySegmentAudioOverrides: [UUID: PrimarySegmentAudioOverrides],
                     externalClips: [AudioClip]? = nil, speech: [OverlayTiming]? = nil) {
        guard installedAudio != audio || installedAudioOverrides != primarySegmentAudioOverrides
            || installedExternalClips != externalClips || installedSpeech != speech else { return }
        mixRevision &+= 1
        installedAudio = audio
        installedAudioOverrides = primarySegmentAudioOverrides
        installedExternalClips = externalClips
        installedSpeech = speech
        guard let prepared = installedTimelineAudio else { return }
        discardRepeatHead()
        // A reorder can retime every linked sound. Never apply the new
        // automation to the old composition while its replacement loads.
        // install() consumes the latest settings when it builds the new item.
        if let externalClips, let request = preparedMedia?.request,
           !request.matchesAudioPlacement(externalClips) { return }
        primaryPlayer?.item?.audioMix = prepared.mix(audio: audio, overrides: primarySegmentAudioOverrides,
            externalClips: externalClips, speech: speech)
        if !isPlaying { anticipatePlayback() }
    }

    /// Reviews a camera timing edit only after the rebuilt camera composition
    /// is installed. Owning this sequence beside the sole transport owner lets
    /// inspector and timeline edits share one cancellable audition instead of
    /// racing two independent playback tasks.
    func scheduleCameraSyncAudition(at requestedOutputTime: TimeInterval) {
        cancelCameraSyncAudition()
        pendingCameraSyncAudition = EditorCameraSyncAuditionRequest(
            id: UUID(),
            outputTime: EditorPlaybackClockPolicy.clampedTime(
                requestedOutputTime,
                duration: duration
            ),
            previousPlaybackTimingRevision: cameraTimingRevision
        )
        pause()
        startPendingCameraSyncAuditionIfReady()
    }

    func cancelCameraSyncAudition() {
        let wasActive = cameraSyncAuditionIsActive
        pendingCameraSyncAudition = nil
        activeCameraSyncAuditionID = nil
        cameraSyncAuditionTask?.cancel()
        cameraSyncAuditionTask = nil
        guard wasActive else { return }
        if isPlaying {
            pause()
        } else {
            // An exact seek can still be pending before playback flips to true.
            // Invalidate it as well, otherwise its resume callback can start an
            // audition after the user has already closed sync editing.
            playbackStartToken &+= 1
            seekToken &+= 1
            cameraSeekToken &+= 1
            primarySeekIsPending = false
            cameraSeekIsPending = false
            primaryPlayer?.cancelPendingSeeks()
            cameraPlayer?.cancelPendingSeeks()
        }
    }

    private func handleCameraSyncAuditionLifecycleChange() {
        switch lifecycle {
        case .ready:
            startPendingCameraSyncAuditionIfReady()
        case .failed, .empty:
            outputWarmup.cancel()
            cancelCameraSyncAudition()
        case .preparing:
            break
        }
    }

    private func startPendingCameraSyncAuditionIfReady() {
        guard let request = pendingCameraSyncAudition,
              case .ready = lifecycle,
              cameraTimingRevision != request.previousPlaybackTimingRevision else { return }
        pendingCameraSyncAudition = nil
        activeCameraSyncAuditionID = request.id

        let startTime = max(request.outputTime - 0.35, 0)
        let endTime = min(request.outputTime + 1.25, duration)
        seek(to: startTime, pausing: true, resumeAfterCompletion: true)

        cameraSyncAuditionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Use the media clock: exact seek and decoder startup must not
            // consume the short review window.
            for _ in 0..<100 {
                do {
                    try await Task.sleep(for: .milliseconds(40))
                } catch {
                    return
                }
                guard self.activeCameraSyncAuditionID == request.id else { return }
                if self.outputTime >= endTime - 0.015 {
                    self.finishCameraSyncAudition(request)
                    return
                }
            }
            guard self.activeCameraSyncAuditionID == request.id else { return }
            self.finishCameraSyncAudition(request)
        }
    }

    private func finishCameraSyncAudition(
        _ request: EditorCameraSyncAuditionRequest
    ) {
        guard activeCameraSyncAuditionID == request.id else { return }
        pause()
        seek(to: request.outputTime, pausing: true)
        activeCameraSyncAuditionID = nil
        cameraSyncAuditionTask = nil
    }

    /// Replaces only the camera transport after a sync-anchor edit. The
    /// audio-bearing primary player and its video output remain untouched, so
    /// repeated lip-sync nudges cannot blank the canvas or rebuild long audio
    /// compositions.
    private func installCameraTimingUpdate(
        _ prepared: EditorPreparedMedia,
        requestedInstall: UInt64
    ) async {
        guard let endpoints else {
            preparedMedia = prepared
            return
        }
        let bundle = prepared.composition
        let cameraItem = bundle.cameraPlaybackItem(frameRate: frameRate)
        let cameraOutput = cameraItem.map { item in
            let output = AVPlayerItemVideoOutput(
                pixelBufferAttributes: EditorPlaybackMediaEndpoints.pixelBufferAttributes
            )
            item.add(output)
            return output
        }
        let replacementPlayer = cameraItem.map { transportFactory($0, true) }
        var target = EditorPlaybackClockPolicy.clampedTime(outputTime, duration: duration)
        var firstCameraImage: NSImage?
        // The primary transport is still interactive during a timing edit.
        // Follow a new resting position across either suspension. An advancing
        // player instead joins its current clock below, without chasing ticks.
        while let replacementPlayer, let cameraOutput,
              prepared.plan.camera?.contains(outputTime: target) == true {
            let itemTime = CMTime(seconds: target, preferredTimescale: 60_000)
            let finished = await replacementPlayer.seekTransport(
                to: itemTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, installToken == requestedInstall else { break }
            if finished, !isPlaying, abs(outputTime - target) < 0.000_001 {
                firstCameraImage = await loadInitialFrame(
                    cameraOutput, itemTime,
                    bundle.previewMetadata(screenSize: nil, cameraSize: cameraItem?.videoComposition?.renderSize)
                        .frame(at: target).cameraTransform
                )
            }
            guard !Task.isCancelled, installToken == requestedInstall else { break }
            let latest = EditorPlaybackClockPolicy.clampedTime(outputTime, duration: duration)
            if isPlaying && primaryPlayer?.playbackClockIsAdvancing == true {
                target = latest
                firstCameraImage = nil
                break
            }
            guard abs(latest - target) >= 0.000_001 else { break }
            firstCameraImage = nil
            target = latest
        }
        guard !Task.isCancelled, installToken == requestedInstall else {
            replacementPlayer?.pauseTransport()
            return
        }

        // Swapping the camera invalidates an in-flight start that was waiting
        // for the old pair. Transfer that user intent to the new pair.
        let restartPendingPlay = isPlaying && (primarySeekIsPending || cameraSeekIsPending)
            && primaryPlayer?.playbackClockIsAdvancing != true
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cameraPlayer?.cancelPendingSeeks()
        cameraPlayer?.pauseTransport()
        cameraPlayer = replacementPlayer
        preparedMedia = prepared
        let nextCameraSourceID = bundle.frameMetadata(at: target).cameraSlice?.sourceID
        let cameraBridge = pausedCameraSourceID == nextCameraSourceID ? pausedCameraImage : nil
        pausedCameraSourceID = nextCameraSourceID
        pausedCameraImage = isPlaying ? nil : firstCameraImage ?? cameraBridge
        self.endpoints = EditorPlaybackMediaEndpoints(
            generation: endpoints.generation,
            screenOutput: endpoints.screenOutput,
            cameraOutput: cameraOutput
        )
        lastCameraAvailability = self.cameraIsAvailable(at: target)
        advanceDiscontinuity()

        if restartPendingPlay {
            startPlaybackFromCurrentPosition()
            return
        }
        guard let replacementPlayer, lastCameraAvailability else { return }
        if isPlaying, let primaryPlayer, primaryPlayer.playbackClockIsAdvancing {
            let currentMasterTime = EditorPlaybackClockPolicy.clampedTime(
                primaryPlayer.currentTimeSeconds,
                duration: duration
            )
            let sharedHostTime = CMClockGetTime(CMClockGetHostTimeClock())
                + CMTime(seconds: 0.010, preferredTimescale: 60_000)
            replacementPlayer.playTransport(
                at: CMTime(seconds: currentMasterTime, preferredTimescale: 60_000),
                hostTime: sharedHostTime,
                rate: primaryPlayer.playbackRate
            )
        } else {
            replacementPlayer.pauseTransport()
        }
    }

    /// A player can still report .ready for the previous edit before the
    /// replacement audio graph exists. Never start that audio on Space.
    func togglePlaybackFromUserIntent(for sequence: SourceSequence) {
        if voiceover.isActive {
            voiceover.finish(keep: voiceover.phase == .recording)
            return
        }
        if canPlay, playingOrStarting || !awaitsPictureEdit(sequence) {
            deferredPlaybackIntent = false
            playingOrStarting ? pause() : play()
        } else if acceptsPlaybackIntent {
            deferredPlaybackIntent.toggle()
            queuedPlaybackEdit = deferredPlaybackIntent ? sequence : nil
        }
    }

    var acceptsPlaybackIntent: Bool {
        if case .preparing = lifecycle { return true }
        return canPlay
    }

    /// Superseding the edit (e.g. immediate undo) must not play that
    /// deferred command later when a different timeline becomes ready.
    func cancelSupersededPlayback(for sequence: SourceSequence?) {
        guard let queuedPlaybackEdit else { return }
        if sequence?.matchesStructure(of: queuedPlaybackEdit) != true { deferredPlaybackIntent = false }
    }

    func play() {
        guard isPreviewActive else { return }
        guard canPlay else { return }
        MediaAudition.shared.stop()
        if outputTime >= duration - 0.000_1 {
            seek(to: 0, pausing: true, resumeAfterCompletion: true)
            return
        }
        startPlaybackFromCurrentPosition()
    }

    /// Overlap hardware startup with file inspection on first open. The
    /// prepared composition is checked again before holding the output.
    func anticipateOpening(_ request: EditorMediaRequest, audio: AudioStyle, recordsSystemAudio: Bool) {
        guard primaryPlayer == nil, isPreviewActive, !isPlaying, !outputWarmup.pending else { return }
        let mic = request.microphone != nil || request.additionalSources.values.contains { $0.microphone != nil }
        if (recordsSystemAudio && !audio.isSystemMuted && audio.systemVolume > 0)
            || (mic && !audio.isMicrophoneMuted && audio.microphoneVolume > 0)
            || request.audioClips.contains(where: { !$0.isMuted && $0.volume > 0 }) {
            outputWarmup.begin()
        }
    }

    func noteEditorInput() {
        guard !isPlaying, isPreviewActive else { return }
        if outputWarmup.pending { outputWarmup.noteEditorInput() }
        else if outputWarmup.wantsInteractionWake { anticipatePlayback() }
    }

    func anticipatePlayback(afterPlayback: Bool = false) {
        guard isPreviewActive, !isPlaying, !scrubIsActive, canPlay else { return }
        guard outputTime < duration, let player = primaryPlayer as? AVPlayer,
              !player.isMuted, player.volume > 0, let bundle = preparedMedia?.composition
        else { outputWarmup.cancel(); return }
        let audio = installedAudio
        let system = bundle.hasSystemAudio && !audio.isSystemMuted && audio.systemVolume > 0
        let mic = bundle.hasMicrophoneAudio && !audio.isMicrophoneMuted && audio.microphoneVolume > 0
        let cues = bundle.interactionTracks.contains { $0.channel.volume(in: audio.soundMix) > 0 }
        guard system || mic || cues || bundle.externalAudioWithSegmentVolumes(
            installedAudioOverrides, externalClips: installedExternalClips
        ).contains(where: { !$0.clip.isMuted && $0.clip.volume > 0 })
        else { outputWarmup.cancel(); return }
        outputWarmup.begin(afterPlayback: afterPlayback)
    }

    /// Only prime the parked master after the last exact seek. Never queue a
    /// seek, move the playhead or wait for an idle preparation on Space.
    private func scheduleIdlePreroll() {
        idlePreroll?.cancel()
        guard isPreviewActive, !isPlaying, !scrubIsActive,
              let player = primaryPlayer as? AVPlayer, outputTime < duration else { return }
        let token = seekToken
        idlePreroll = Task { @MainActor [weak self, weak player] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !Task.isCancelled, let self, let player, self.primaryPlayer === player,
                  self.isPreviewActive, !self.isPlaying, !self.primarySeekIsPending,
                  self.seekToken == token, !self.scrubIsActive, self.hoverPreviewTime == nil,
                  self.hoverSeekInFlightCount == 0, self.hoverSeekTask == nil,
                  abs(player.currentTimeSeconds - self.outputTime) < 0.002 else { return }
            _ = await player.prerollTransport(atRate: self.reviewSpeed.rate)
            if !Task.isCancelled { self.idlePreroll = nil }
        }
    }

    private func startPlaybackFromCurrentPosition() {
        guard isPreviewActive, canPlay, let primaryPlayer else { return }
        if pauseAlignment == seekToken, !scrubIsActive, hoverSeekTask == nil, hoverPreviewTime == nil {
            // Reading AVPlayer.currentTime() while it flushes the audio queue
            // can block the UI. Let the in-flight seek consume this intent.
            primarySeekIsPending = true
            isPlaying = true
            return
        }
        if let idlePreroll {
            idlePreroll.cancel()
            self.idlePreroll = nil
            (primaryPlayer as? AVPlayer)?.cancelPendingPrerolls()
        }
        let target = EditorPlaybackClockPolicy.clampedTime(outputTime, duration: duration)
        let hadHoverPreview = hoverPreviewTime != nil || hoverSeekInFlightCount > 0 || hoverSeekTask != nil
        let hadPendingPrimarySeek = primarySeekIsPending
        let hadPendingCameraSeek = cameraSeekIsPending
        // Every play request takes ownership from both published and in-flight
        // hover seeks. The logical playhead is the only start position.
        endHoverPreview(restoreTransport: false)
        cancelScrubScheduling()
        scrubIsActive = false
        cancelPausedFrameDecode()
        playbackStartToken &+= 1
        seekToken &+= 1
        cameraSeekToken &+= 1
        let requestedStart = playbackStartToken
        let requestedSeek = seekToken
        let requestedCameraSeek = cameraSeekToken
        let requestedGeneration = endpoints?.generation
        let camera = cameraIsAvailable(at: target) ? cameraPlayer : nil
        let primaryTime = primaryPlayer.currentTimeSeconds
        let primaryNeedsSeek = hadHoverPreview
            || hadPendingPrimarySeek
            || !primaryTime.isFinite
            || abs(primaryTime - target) > 0.002
        let cameraNeedsSeek: Bool
        if let camera {
            let cameraTime = camera.currentTimeSeconds
            cameraNeedsSeek = hadHoverPreview
                || hadPendingCameraSeek
                || !cameraTime.isFinite
                || abs(cameraTime - target) > 0.025
        } else {
            cameraNeedsSeek = false
        }

        // Fast path: when pause/seek/install already parked the decoders at
        // `target`, start playing immediately without flushing the GOP buffer
        // with redundant exact seeks (saves 150–400 ms on 4K/5K streams).
        if !primaryNeedsSeek && !cameraNeedsSeek {
            primarySeekIsPending = false
            cameraSeekIsPending = false
            pausedScreenImage = nil
            pausedCameraImage = nil
            latestOutputTime = target
            isPlaying = true
            primaryPlayer.playTransport()
            synchronizeCamera(to: target)
            notifyNativeTimelineObservers()
            return
        }

        primaryPlayer.pauseTransport()
        cameraPlayer?.pauseTransport()
        if primaryNeedsSeek { primaryPlayer.cancelPendingSeeks() }
        if cameraNeedsSeek { cameraPlayer?.cancelPendingSeeks() }
        primarySeekIsPending = primaryNeedsSeek
        cameraSeekIsPending = camera != nil && cameraNeedsSeek
        isPlaying = true
        let itemTime = CMTime(seconds: target, preferredTimescale: 60_000)
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.playbackStartToken == requestedStart && self.seekToken == requestedSeek
                && self.cameraSeekToken == requestedCameraSeek
                && self.endpoints?.generation == requestedGeneration && self.isPlaying
        }

        Task { [weak self] in
            guard isCurrent() else { return }
            let sought = await Self.seekForPlayback(
                to: itemTime, primary: primaryNeedsSeek ? primaryPlayer : nil,
                camera: cameraNeedsSeek ? camera : nil
            )
            guard let self, isCurrent() else { return }
            guard sought else {
                self.pause()
                return
            }
            if let camera, cameraNeedsSeek {
                let cameraPrimed = await camera.prerollTransport(atRate: self.reviewSpeed.rate)
                guard isCurrent() else { return }
                guard cameraPrimed else {
                    self.pause()
                    return
                }
            }
            self.primarySeekIsPending = false
            self.cameraSeekIsPending = false
            self.pausedScreenImage = nil
            self.pausedCameraImage = nil
            self.latestOutputTime = target
            primaryPlayer.playTransport()
            self.synchronizeCamera(to: target)
            self.notifyNativeTimelineObservers()
        }
    }

    private(set) var isPreviewActive = true

    /// This controller owns editing playback only. Export uses its own media
    /// readers and must not be paused by window visibility or App Nap policy.
    func setPreviewActive(_ active: Bool) {
        guard active != isPreviewActive else { return }
        if !active, voiceover.isActive { voiceover.finish(keep: voiceover.phase == .recording) }
        isPreviewActive = active
        if active {
            refreshPausedFrames(at: outputTime)
            scheduleIdlePreroll()
            anticipatePlayback()
        } else {
            outputWarmup.cancel()
            deferredPlaybackIntent = false
            endHoverPreview()
            pause()
            playbackStartToken &+= 1
            cameraSeekToken &+= 1
            seekToken &+= 1
            primarySeekIsPending = false
            cameraSeekIsPending = false
            primaryPlayer?.pauseTransport()
            cameraPlayer?.pauseTransport()
            primaryPlayer?.cancelPendingSeeks()
            cameraPlayer?.cancelPendingSeeks()
            cancelPausedFrameDecode()
        }
    }

    /// A stationary edit (crop, marker seek, drag) owns playback even when
    /// the player is still preparing and there is no running clock to stop.
    func cancelQueuedPlayback() {
        deferredPlaybackIntent = false
        resumeSeekToken = nil
    }

    func pause(revealingPlayhead: Bool = true) {
        cancelQueuedPlayback()
        guard isPlaying else { return }
        // Editing a visible timeline object must not scroll away from the
        // pointer merely because editing also stops playback. Carry this
        // intent in the synchronous pause notification, then restore it for
        // the next explicit transport action.
        let previousReveal = allowsTimelineViewportReveal
        allowsTimelineViewportReveal = revealingPlayhead
        defer { allowsTimelineViewportReveal = previousReveal }
        if pauseAlignment == seekToken, primarySeekIsPending {
            isPlaying = false
            primarySeekIsPending = false
            return
        }
        playbackStartToken &+= 1
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cameraPlayer?.cancelPendingSeeks()
        guard let primaryPlayer else {
            isPlaying = false
            return
        }
        let wasAdvancing = !primarySeekIsPending && primaryPlayer.playbackClockIsAdvancing
        let sampled = EditorPlaybackClockPolicy.clampedTime(
            !wasAdvancing
                ? outputTime : max(outputTime, primaryPlayer.currentTimeSeconds),
            duration: duration
        )
        seekToken &+= 1
        primaryPlayer.cancelPendingSeeks()
        primaryPlayer.pauseTransport()
        cameraPlayer?.pauseTransport()
        primarySeekIsPending = false
        latestOutputTime = sampled
        isPlaying = false
        // Pausing at the transport's current sample is not a timeline
        // discontinuity. Advancing the epoch here invalidated the last valid
        // camera pixel before the exact paused-frame decoder finished, so the
        // camera disappeared for one render whenever Space paused playback.
        // Keep the live frame as the bridge; the exact paused pair replaces it
        // atomically as soon as decoding completes.
        refreshPausedFrames(at: sampled)
        if wasAdvancing, isPreviewActive, sampled < duration, let player = primaryPlayer as? AVPlayer,
           let composition = preparedMedia?.composition,
           !composition.mixedAudioTracks.isEmpty {
            alignPausedAudio(player, at: sampled)
        } else {
            scheduleIdlePreroll()
        }
    }

    /// AVPlayer can report the paused time yet resume at the end of its
    /// buffered audio (about 0.6 s ahead in a multitrack project). Re-anchor
    /// the master without invalidating the paused camera or the display clock.
    private func alignPausedAudio(_ player: AVPlayer, at time: TimeInterval) {
        let token = seekToken
        pauseAlignment = token
        player.seek(to: CMTime(seconds: time, preferredTimescale: 60_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.primaryPlayer === player, self.isPreviewActive,
                      self.pauseAlignment == token, self.seekToken == token else { return }
                self.pauseAlignment = nil
                if self.isPlaying, self.primarySeekIsPending {
                    self.primarySeekIsPending = !finished
                    self.startPlaybackFromCurrentPosition()
                } else if finished {
                    self.scheduleIdlePreroll()
                    self.anticipatePlayback(afterPlayback: true)
                }
            }
        }
    }

    func seek(
        to requestedTime: TimeInterval,
        pausing: Bool = true,
        resumeAfterCompletion: Bool = false,
        loadsPausedFrame: Bool = true
    ) {
        if pausing || resumeAfterCompletion {
            cancelQueuedPlayback()
            if resumeAfterCompletion, lifecycle == .preparing { deferredPlaybackIntent = true }
        }
        guard let primaryPlayer else {
            seekToken &+= 1
            latestOutputTime = preparedMedia == nil ? requestedTime
                : EditorPlaybackClockPolicy.clampedTime(requestedTime, duration: duration)
            advanceDiscontinuity()
            if loadsPausedFrame { refreshPausedFrames(at: latestOutputTime) }
            return
        }
        // 显式 seek（键盘步进、点击标尺等）接管传输层，悬浮预览立即让位。
        endHoverPreview(restoreTransport: false)
        let target = EditorPlaybackClockPolicy.clampedTime(requestedTime, duration: duration)
        playbackStartToken &+= 1
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cameraPlayer?.cancelPendingSeeks()
        seekToken &+= 1
        let requestedSeek = seekToken
        let requestedGeneration = endpoints?.generation
        resumeSeekToken = resumeAfterCompletion && canPlay ? requestedSeek : nil
        primarySeekIsPending = true
        if pausing {
            primaryPlayer.pauseTransport()
            cameraPlayer?.pauseTransport()
            isPlaying = false
        }
        primaryPlayer.cancelPendingSeeks()
        cancelPausedFrameDecode()
        // 保留上一张暂停帧继续显示：异步精确 seek + 新帧解码完成前不黑屏，
        // 快速拖动播放头时旧帧短暂停留远比全程黑帧好。
        latestOutputTime = target
        advanceDiscontinuity()
        Task { [weak self] in
            guard self?.seekToken == requestedSeek else { return }
            let finished = await primaryPlayer.seekTransport(
                to: CMTime(seconds: target, preferredTimescale: 60_000),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard let self,
                  self.seekToken == requestedSeek,
                  self.endpoints?.generation == requestedGeneration else { return }
            let resume = self.resumeSeekToken == requestedSeek
            self.resumeSeekToken = nil
            self.primarySeekIsPending = false
            guard finished else { return }
            self.latestOutputTime = target
            if resume {
                self.startPlaybackFromCurrentPosition()
            } else if !self.isPlaying {
                self.synchronizeCamera(to: target, force: true)
                if loadsPausedFrame {
                    self.refreshPausedFrames(at: target, seekToken: requestedSeek)
                    self.scheduleIdlePreroll()
                    self.anticipatePlayback()
                } else {
                    // A throttled scrub seek is already decoded by AVPlayer.
                    // Publish only after it lands so the stationary surface
                    // pulls that frame without launching another generator.
                    self.advanceDiscontinuity()
                }
            } else {
                self.synchronizeCamera(to: target, force: true)
                self.notifyNativeTimelineObservers()
            }
        }
    }


    /// The renderer reads AVFoundation's timebase directly. This snapshot is
    /// replaced on transport/seek changes, never on timeline viewport changes.
    var previewPlaybackSource: PreviewPlaybackSource? {
        guard isPlaying, !primarySeekIsPending, let preparedMedia, let endpoints,
              let player = primaryPlayer as? AVPlayer, let clock = player.currentItem?.timebase else { return nil }
        return PreviewPlaybackSource(clock: clock, cameraPlayer: cameraPlayer as? AVPlayer,
            generation: endpoints.generation, discontinuityID: discontinuityID,
            metadata: preparedMedia.composition.previewMetadata(
                screenSize: player.currentItem?.videoComposition?.renderSize,
                cameraSize: cameraPlayer?.item?.videoComposition?.renderSize), startTime: outputTime,
            cameraFrameRates: preparedMedia.payload.inventoriesBySource.mapValues { $0.camera.videoFrameRate ?? 30 },
            timelinePreview: timelinePreviews.current(generation: endpoints.generation))
    }

    func acceptPreviewProgress(_ tick: EditorPlaybackRenderTick) {
        guard isPlaying, !primarySeekIsPending, tick.mediaGeneration == endpoints?.generation,
              tick.discontinuityID == discontinuityID else { return }
        latestOutputTime = tick.outputTime
        lastCameraAvailability = tick.cameraIsAvailable
    }

    /// An edit can move the playhead before the replacement players have
    /// sought their first frames. A tick from the old composition is valid
    /// for its own sequence only, even when both durations are identical.
    func awaitsPictureEdit(_ committed: SourceSequence, canvasGeneration: UInt64? = nil) -> Bool {
        guard let preparedMedia else { return false }
        // A quick delete/undo can restore the same sequence while the canvas
        // still has the intervening edit's camera plan and source dimensions.
        if let canvasGeneration, canvasGeneration != preparedMedia.generation { return true }
        return !preparedMedia.request.sourceSequence.matchesStructure(of: committed)
    }

    var stationaryRenderTick: EditorPlaybackRenderTick? {
        guard let generation = endpoints?.generation ?? preparedMedia?.generation else { return nil }
        let time = EditorPlaybackClockPolicy.clampedTime(scrubIsActive ? (scrubPreviewTime ?? outputTime) : outputTime, duration: duration)
        let frame = preparedMedia?.composition.frameMetadata(at: time)
        return EditorPlaybackRenderTick(
            mediaGeneration: generation,
            discontinuityID: discontinuityID,
            outputTime: time,
            itemTime: CMTime(seconds: time, preferredTimescale: 60_000),
            cameraIsAvailable: frame?.usesPrimaryFrameForCamera == true || cameraIsAvailable(at: time) || (endpoints == nil && pausedCameraImage != nil),
            isPlaying: false,
            sourceFrame: frame
        )
    }

    func invalidate() {
        voiceover.finish(keep: false)
        installToken &+= 1
        deferredPlaybackIntent = false
        cancelScrubScheduling()
        scrubIsActive = false
        primarySeekIsPending = false
        teardownTransport(resetTime: true)
        // `cacheIntermediates: false` prevents graph caching, but Core Image
        // can still retain render-target IOSurfaces used to turn the first
        // player pixel buffer into an NSImage. The controller may outlive the
        // visible SwiftUI tree briefly during AppKit window teardown, so clear
        // that private pool at the explicit editor lifecycle boundary.
        initialFrameContext.clearCaches()
        lifecycle = .empty
        cameraTimingRevision = 0
        errorMessage = nil
    }

    func synchronizeCamera(to time: TimeInterval, force: Bool = false, exact: Bool = true) {
        guard let primaryPlayer, let cameraPlayer, let preparedMedia else { return }
        // Control changes may start a primed camera once. Continuous drift and
        // gap handling belong to the render engine, with no UI seek loop.
        if isPlaying {
            if primaryPlayer.playbackClockIsAdvancing {
                cameraPlayer.playTransport(at: CMTime(seconds: primaryPlayer.currentTimeSeconds, preferredTimescale: 60_000),
                    hostTime: CMClockGetTime(CMClockGetHostTimeClock()), rate: primaryPlayer.playbackRate)
            }
            return
        }
        let available = preparedMedia.plan.camera?.contains(outputTime: time) == true
        let cameraFrameRate = preparedMedia.plan.camera?.slice(atOutputTime: time).flatMap {
            preparedMedia.payload.inventoriesBySource[$0.sourceID]?.camera.videoFrameRate
        } ?? 30
        let action = EditorCameraSyncPolicy.action(
            outputTime: time,
            isAvailable: available,
            cameraTime: cameraPlayer.currentTimeSeconds,
            masterRate: 0,
            cameraRate: cameraPlayer.playbackRate,
            cameraFrameRate: cameraFrameRate,
            hasPendingSeek: cameraSeekIsPending,
            force: force
        )
        switch action {
        case .pauseAndHide:
            cameraPlayer.pauseTransport()
            cameraSeekToken &+= 1
            cameraSeekIsPending = false
        case .waitForPendingSeek, .none:
            break
        case let .matchRate(rate):
            if rate == 0 {
                cameraPlayer.pauseTransport()
            } else {
                cameraPlayer.playTransport(
                    at: CMTime(seconds: time, preferredTimescale: 60_000),
                    hostTime: CMClockGetTime(CMClockGetHostTimeClock()),
                    rate: rate
                )
            }
        case let .seek(target, tolerance):
            cameraSeekToken &+= 1
            let requestedCameraSeek = cameraSeekToken
            let requestedGeneration = endpoints?.generation
            cameraSeekIsPending = true
            if force { cameraPlayer.cancelPendingSeeks() }
            let toleranceTime = CMTime(seconds: exact ? tolerance : max(tolerance, 0.12), preferredTimescale: 60_000)
            let seekTolerance = (force && exact) ? CMTime.zero : toleranceTime
            Task { [weak self] in
                let finished = await cameraPlayer.seekTransport(
                    to: CMTime(seconds: target, preferredTimescale: 60_000),
                    toleranceBefore: seekTolerance,
                    toleranceAfter: seekTolerance
                )
                guard let self,
                      self.cameraSeekToken == requestedCameraSeek,
                      self.endpoints?.generation == requestedGeneration else { return }
                self.cameraSeekIsPending = false
                guard finished else {
                    // seek 失败：相机停在陈旧位置。强制暂停，避免过期帧继续
                    // 参与合成；下一次同步周期会自然重试。
                    self.cameraPlayer?.pauseTransport()
                    return
                }
                guard self.cameraIsAvailable(at: target) else { return }
                if self.isPlaying {
                    self.synchronizeCamera(to: target)
                } else {
                    self.cameraPlayer?.pauseTransport()
                    // Publish the landed auxiliary frame, including hover seeks.
                    self.advanceDiscontinuity()
                }
            }
        }
    }

    /// The end notification can arrive several display frames after the
    /// audio clock reaches the last sample. Allow for both the main-thread
    /// handoff and Metal's two queued frames. The new clock stays negative
    /// until the scheduled boundary, while the prior audio finishes.
    func tickRepeatHead(at time: Double, rate: Double) -> Bool {
        guard isPreviewActive, !cameraSyncAuditionIsActive, time.isFinite,
              rate.isFinite else { return false }
        let remaining = (duration - time) / (rate > 0 ? rate : Double(reviewSpeed.rate))
        if let head = repeatHead, head.scheduled {
            if !head.stillAligned(with: remaining) {
                discardRepeatHead()
            } else if remaining <= 3.5 / Double(PreviewAnimationCadence.framesPerSecond) {
                return adoptRepeatHead()
            } else if rate <= 0 {
                discardRepeatHead()
            }
            return false
        }
        guard rate > 0, remaining > 0, remaining < 1.15 else { return false }
        if repeatHead == nil {
            guard remaining > 0.32, let screen = (primaryPlayer as? AVPlayer)?.currentItem else { return false }
            repeatHead = PreviewRepeatHead(screen: screen, camera: cameraPlayer?.item,
                                           volume: monitorLevel, speed: reviewSpeed.rate)
        }
        repeatHead?.prepare(remaining: remaining)
        return false
    }

    private func discardRepeatHead() {
        finishingPlayer?.pauseTransport()
        finishingPlayer = nil
        repeatHead?.cancel()
        repeatHead = nil
    }

    private func adoptRepeatHead() -> Bool {
        guard let head = repeatHead, let time = head.readyTime(),
              let generation = endpoints?.generation else { return false }
        let retiring = primaryPlayer as? AVPlayer
        repeatHead = nil
        timelineLink?.invalidate()
        cameraPlayer?.pauseTransport()
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        primaryPlayer = head.main.player
        cameraPlayer = head.camera?.player
        endpoints = EditorPlaybackMediaEndpoints(generation: generation, screenOutput: head.main.output,
                                                cameraOutput: head.camera?.output)
        latestOutputTime = time
        advanceDiscontinuity()
        lastCameraAvailability = cameraIsAvailable(at: time)
        installObservers(for: head.main.item)
        timelineLink = EditorTimelineClock.start(for: self)
        if let retiring {
            finishingPlayer = retiring
            Task { @MainActor [weak self, weak retiring] in
                try? await Task.sleep(for: .milliseconds(130))
                if let self, let retiring, self.finishingPlayer === retiring {
                    retiring.pauseTransport()
                    self.finishingPlayer = nil
                }
            }
        }
        return true
    }

    private func installObservers(for item: AVPlayerItem) {
        removeObservers()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.primaryPlayer?.item === item,
                      self.isPlaying, !self.primarySeekIsPending else { return }
                if self.voiceover.phase == .recording {
                    self.voiceover.reachedEnd()
                    return
                }
                if self.repeatsPreview, self.activeCameraSyncAuditionID == nil,
                   self.isPreviewActive, self.canPlay {
                    if self.adoptRepeatHead() { return }
                    // Stay in playback mode across a repeat. A pause would
                    // tear down the render clock, refresh every filmstrip and
                    // serialize the camera seek behind the master seek.
                    self.latestOutputTime = 0
                    self.advanceDiscontinuity()
                    self.startPlaybackFromCurrentPosition()
                } else {
                    self.seek(to: 0, pausing: true)
                }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey]
                as? Error)?.localizedDescription ?? "预览播放失败"
            Task { @MainActor in
                guard let self else { return }
                self.primaryPlayer?.pauseTransport()
                self.cameraPlayer?.pauseTransport()
                self.playbackStartToken &+= 1
                self.cameraSeekToken &+= 1
                self.cameraSeekIsPending = false
                self.isPlaying = false
                self.deferredPlaybackIntent = false
                self.lifecycle = .failed(message)
                self.errorMessage = message
            }
        }
    }

    func cameraIsAvailable(at time: TimeInterval) -> Bool {
        cameraPlayer != nil
            && preparedMedia?.plan.camera?.contains(outputTime:
                EditorPlaybackClockPolicy.frameLookupTime(time, duration: duration)) == true
    }


    private func loadInitialFrame(
        _ output: AVPlayerItemVideoOutput,
        _ itemTime: CMTime,
        _ preferredTransform: CGAffineTransform
    ) async -> NSImage? {
        if let suppliedInitialFrameProvider {
            return await suppliedInitialFrameProvider(
                output,
                itemTime,
                preferredTransform
            )
        }
        let installation = installToken
        return await Self.waitForInitialFrame(
            output: output,
            itemTime: itemTime,
            preferredTransform: preferredTransform,
            context: initialFrameContext,
            outputColorSpace: initialFrameColorProfile?.outputColorSpace
        ) { [weak self] in
            // A newer install may have taken over the same camera while
            // the first native pixel pull ran off the main actor.
            guard self?.installToken == installation else { return .cancelled }
            let waiter = InitialFrameMediaDataWaiter(output: output)
            return await waiter.wait(for: itemTime, timeout: .milliseconds(520))
        }
    }

    /// Wait for the player output that will drive live preview; do not start a
    /// second AVAssetImageGenerator over a long audio-bearing composition.
    /// The latter made opening a long project run an offline mix end to end.
    /// Marked `nonisolated` so 4K/5K GPU-to-CPU `createCGImage` readback never
    /// blocks `@MainActor`.
    private nonisolated static func waitForInitialFrame(
        output: AVPlayerItemVideoOutput,
        itemTime: CMTime,
        preferredTransform: CGAffineTransform,
        context: CIContext,
        outputColorSpace: CGColorSpace?,
        waitForData: @MainActor @Sendable () async -> InitialFrameMediaDataWaiter.Outcome
    ) async -> NSImage? {
        func imageIfAvailable() -> NSImage? {
            guard let pixelBuffer = output.copyPixelBuffer(
                forItemTime: itemTime,
                itemTimeForDisplay: nil
            ) else { return nil }
            var image = CIImage(cvPixelBuffer: pixelBuffer)
                .transformed(by: preferredTransform)
            let extent = image.extent.integral
            guard !extent.isEmpty, !extent.isInfinite else { return nil }
            image = image.transformed(
                by: CGAffineTransform(
                    translationX: -extent.minX,
                    y: -extent.minY
                )
            )
            let normalizedExtent = image.extent.integral
            let cgImage: CGImage?
            if let outputColorSpace {
                cgImage = context.createCGImage(
                    image,
                    from: normalizedExtent,
                    format: .BGRA8,
                    colorSpace: outputColorSpace
                )
            } else {
                cgImage = context.createCGImage(image, from: normalizedExtent)
            }
            guard let cgImage else { return nil }
            return NSImage(
                cgImage: cgImage,
                size: NSSize(width: cgImage.width, height: cgImage.height)
            )
        }

        if Task.isCancelled { return nil }
        if let image = imageIfAvailable() { return image }

        switch await waitForData() {
        case .ready: break
        case .timedOut: return Task.isCancelled ? nil : imageIfAvailable()
        case .cancelled: return nil
        }

        // AVFoundation deliberately delivers the callback shortly before the
        // sample. A bounded tail handles that documented advance interval;
        // the normal path succeeds immediately and the old 75-wakeup polling
        // loop is gone.
        for attempt in 0..<10 {
            if Task.isCancelled { return nil }
            if let image = imageIfAvailable() { return image }
            if attempt < 9 {
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        return nil
    }

    private func teardownTransport(resetTime: Bool) {
        // During the first preparation there has been no decoder or
        // transport clock to retire. Publishing a discontinuity now redraws
        // the still-empty canvas and starts and cancels a second layout.
        if !resetTime, primaryPlayer == nil, preparedMedia == nil, endpoints == nil,
           lifecycle == .empty || lifecycle == .preparing { return }
        // Install retires old decoders before publishing a new generation.
        // A pending initial preparation is owned by the editor until close.
        if resetTime { outputWarmup.cancel() }
        pauseAlignment = nil
        idlePreroll?.cancel()
        idlePreroll = nil
        playbackStartToken &+= 1
        cancelScrubScheduling()
        scrubIsActive = false
        endHoverPreview(restoreTransport: false)
        primarySeekIsPending = false
        cancelPausedFrameDecode()
        removeObservers()
        primaryPlayer?.pauseTransport()
        cameraPlayer?.pauseTransport()
        primaryPlayer = nil
        installedTimelineAudio = nil
        cameraPlayer = nil
        preparedMedia = nil
        endpoints = nil
        pausedScreenImage = nil
        pausedCameraImage = nil
        isPlaying = false
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        duration = 0
        if resetTime {
            latestOutputTime = 0
        }
        advanceDiscontinuity()
    }

    private func removeObservers() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
    }

    func advanceDiscontinuity() {
        discardRepeatHead()
        discontinuityID &+= 1
    }



}
