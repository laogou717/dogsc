import AppKit
import AVFoundation
import Combine
import CoreImage
import Observation
import os
import QuartzCore
import RecorderCore

private struct EditorCameraSyncAuditionRequest: Equatable {
    let id: UUID
    let outputTime: TimeInterval
    let previousPlaybackTimingRevision: UInt64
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
    let restingClock = EditorPlaybackRestingClock()
    private(set) var duration: TimeInterval = 0 {
        didSet {
            if oldValue != duration { notifyNativeTimelineObservers() }
        }
    }
    private(set) var endpoints: EditorPlaybackMediaEndpoints?
    private(set) var hasPausedScreenFrame = false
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
    let frameClock = EditorPlaybackFrameClock()
    @ObservationIgnored private(set) var discontinuityID: UInt64 = 0 {
        didSet { frameClock.revision &+= 1 }
    }
    private(set) var errorMessage: String?
    private(set) var cameraTimingRevision: UInt64 = 0 {
        didSet { startPendingCameraSyncAuditionIfReady() }
    }
    @ObservationIgnored var latestOutputTime: TimeInterval = 0 {
        didSet {
            if !isPlaying, !scrubIsActive { restingClock.publish(latestOutputTime) }
            if abs(oldValue - latestOutputTime) > 0.000_001 {
                if outputWarmup.pending, isPlaying, !primarySeekIsPending, latestOutputTime > oldValue {
                    outputWarmup.cancel()
                }
                notifyNativeTimelineObservers()
            }
        }
    }
    var outputTime: TimeInterval { latestOutputTime }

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
    @ObservationIgnored var hoverPreviewTime: TimeInterval? {
        didSet { if oldValue != hoverPreviewTime { frameClock.revision &+= 1 } }
    }
    @ObservationIgnored var hoverSeekTask: Task<Void, Never>?
    @ObservationIgnored var hoverSeekCoalescer = EditorScrubSeekCoalescer()
    @ObservationIgnored var hoverSeekGeneration: UInt64 = 0
    @ObservationIgnored var hoverSeekInFlightCount = 0
    var primarySeekIsPending = false {
        didSet {
            if oldValue != primarySeekIsPending {
                if primarySeekIsPending { discardRepeatHead() }
                frameClock.revision &+= 1
            }
        }
    }
    @ObservationIgnored var pausedFrameRequests: [PausedPreviewFrameRequest] = []
    private(set) var frameRate = 60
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

    func frameRate(atOutputTime time: TimeInterval) -> Int {
        guard let id = preparedMedia?.composition.frameMetadata(at: time).recordingSourceID,
              let rate = frameRatesBySource[id] else { return frameRate }
        return max(rate, 1)
    }

    var canPlay: Bool {
        guard case .ready = lifecycle else { return false }
        return primaryPlayer != nil && duration > 0
    }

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
                if !reusesCamera { cameraPlayer?.pauseTransport() }
                return
            }
            if seekToken != requestedSeek
                || abs(outputTime - requestedOutputTime) > 0.000_001 { continue }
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
        if showsEarlyFrames, firstScreenImage == nil, pausedScreenTime == safeTime,
           pausedScreenSegmentID == initialFrame.screenSlice?.segmentID {
            firstScreenImage = pausedScreenImage
        }
        let canBridgeCamera = preparedMedia?.request.editorSessionID == prepared.request.editorSessionID
            && pausedCameraSourceID == initialFrame.cameraSlice?.sourceID
            && preparedMedia?.request.cameraInput(for: pausedCameraSourceID) == prepared.request.cameraInput(for: pausedCameraSourceID)
            && prepared.plan.camera?.contains(outputTime: safeTime) == true
        let cameraBridge = canBridgeCamera ? pausedCameraImage : nil
        removeObservers()
        seekToken &+= 1
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cancelPausedFrameDecode()
        primaryPlayer?.pauseTransport()
        self.cameraPlayer?.pauseTransport()
        primaryPlayer?.cancelPendingSeeks()
        self.cameraPlayer?.cancelPendingSeeks()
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
        if let externalClips, let request = preparedMedia?.request,
           !request.matchesAudioPlacement(externalClips) { return }
        primaryPlayer?.item?.audioMix = prepared.mix(audio: audio, overrides: primarySegmentAudioOverrides,
            externalClips: externalClips, speech: speech)
        if !isPlaying { anticipatePlayback() }
    }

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

    func cancelQueuedPlayback() {
        deferredPlaybackIntent = false
        resumeSeekToken = nil
    }

    func pause(revealingPlayhead: Bool = true) {
        cancelQueuedPlayback()
        guard isPlaying else { return }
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
        refreshPausedFrames(at: sampled)
        if wasAdvancing, isPreviewActive, sampled < duration, let player = primaryPlayer as? AVPlayer,
           let composition = preparedMedia?.composition,
           !composition.mixedAudioTracks.isEmpty {
            alignPausedAudio(player, at: sampled)
        } else {
            scheduleIdlePreroll()
        }
    }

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
                    self.advanceDiscontinuity()
                }
            } else {
                self.synchronizeCamera(to: target, force: true)
                self.notifyNativeTimelineObservers()
            }
        }
    }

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

    func awaitsPictureEdit(_ committed: SourceSequence, canvasGeneration: UInt64? = nil) -> Bool {
        guard let preparedMedia else { return false }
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
        initialFrameContext.clearCaches()
        lifecycle = .empty
        cameraTimingRevision = 0
        errorMessage = nil
    }

    func synchronizeCamera(to time: TimeInterval, force: Bool = false, exact: Bool = true) {
        guard let primaryPlayer, let cameraPlayer, let preparedMedia else { return }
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
                    self.cameraPlayer?.pauseTransport()
                    return
                }
                guard self.cameraIsAvailable(at: target) else { return }
                if self.isPlaying {
                    self.synchronizeCamera(to: target)
                } else {
                    self.cameraPlayer?.pauseTransport()
                    self.advanceDiscontinuity()
                }
            }
        }
    }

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
            guard self?.installToken == installation else { return .cancelled }
            let waiter = InitialFrameMediaDataWaiter(output: output)
            return await waiter.wait(for: itemTime, timeout: .milliseconds(520))
        }
    }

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
        if !resetTime, primaryPlayer == nil, preparedMedia == nil, endpoints == nil,
           lifecycle == .empty || lifecycle == .preparing { return }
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
