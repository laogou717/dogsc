import AVFoundation
import Foundation
import os
import RecorderCore
import ScreenCaptureKit

enum NativeScreenRecordingBackendPolicy {
    /// REC-002/REC-003: Apple defines `.nominal` as one logical point to one
    /// captured pixel. A cropped area and an independent window both request
    /// `contentRect * pointPixelScale` output pixels; using `.nominal` there can
    /// first rasterize at point resolution and then enlarge that softer image
    /// into the requested Retina-sized surface. Keep those focused sources at
    /// `.best`. Full-display recording deliberately remains `.nominal`: its
    /// 5K HEVC path is already the dominant WindowServer workload and uses
    /// Apple's direct writer, while the user has not reported full-display
    /// softness.
    static func captureResolution(for source: CaptureSource) -> SCCaptureResolutionType {
        switch source {
        case .window, .area:
            .best
        case .display, .device, .cameraOnly:
            .nominal
        }
    }

    /// REC-001/REC-004/NAT-001: full-display HEVC is the expensive path where
    /// moving every 5K IOSurface through our own callback, timestamp rewrite
    /// and AVAssetWriter queue was measurably starving ScreenCaptureKit. On
    /// macOS 15+, let `SCRecordingOutput` hand those frames directly to Apple's
    /// HEVC writer. A metadata-only monitor still observes the real SCK PTS for
    /// diagnostics and the shared audio/pointer epoch.
    ///
    /// Keep independent-window HEVC on our controllable writer: that path is
    /// already close to 60 fps and depends on `.best` Retina capture semantics.
    /// The proven native H.264 compatibility path remains limited to <=30 fps.
    static func canUseNativeWriter(
        source: CaptureSource,
        codec: CaptureCodec,
        requestedFramesPerSecond: Int,
        nativeAPIIsAvailable: Bool
    ) -> Bool {
        guard nativeAPIIsAvailable else { return false }
        if codec == .h264 {
            return requestedFramesPerSecond <= 30
        }
        return codec == .hevc
            && (source == .display || source == .area)
            && requestedFramesPerSecond <= 60
    }

    static func videoCodecType(for codec: CaptureCodec) -> AVVideoCodecType? {
        switch codec {
        case .h264: .h264
        case .hevc: .hevc
        case .proRes422: nil
        }
    }

    @available(macOS 15.0, *)
    static func nativeCodecIsAvailable(_ codec: CaptureCodec) -> Bool {
        guard let codecType = videoCodecType(for: codec) else { return false }
        return SCRecordingOutputConfiguration().availableVideoCodecTypes.contains(codecType)
    }

    /// REC-001/REC-003: compatibility H.264 stays inside the hardware
    /// encoder's proven 4K operating envelope. HEVC and explicit ProRes keep
    /// the source's native Retina dimensions.
    /// A real 5120x2880/60 recording on the target Studio Display produced only
    /// 1,029 frames in 44.975 seconds (22.88 fps). Preserving unencoded 5K
    /// pixels is not useful when the recording has already lost most frames.
    /// HEVC is the default full-resolution hardware path; ProRes remains the
    /// higher-bandwidth near-lossless option.
    static func captureDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        codec: CaptureCodec,
        legacyH264Maximum: CaptureDimensions
    ) -> CaptureDimensions {
        if codec != .h264 {
            return CaptureDimensions.h264Compatible(
                sourceWidth: sourceWidth,
                sourceHeight: sourceHeight,
                maximumWidth: sourceWidth,
                maximumHeight: sourceHeight
            )
        }
        return CaptureDimensions.h264Compatible(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maximumWidth: legacyH264Maximum.width,
            maximumHeight: legacyH264Maximum.height
        )
    }

    /// REC-003: ScreenCaptureKit must deliver the native Retina surface even
    /// when the final H.264 file stays inside the hardware encoder's 4K
    /// envelope. Asking SCK for the encoded size performs an early desktop
    /// downsample; a later 1.6x/2x edit then enlarges pixels that have already
    /// lost small-text and one-pixel-edge detail. The writer owns the single
    /// native-to-encoded resize instead.
    static func streamSurfaceDimensions(
        sourceWidth: Int,
        sourceHeight: Int
    ) -> CaptureDimensions {
        CaptureDimensions.h264Compatible(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maximumWidth: sourceWidth,
            maximumHeight: sourceHeight
        )
    }

}

protocol NativeScreenRecordingSegmentProtocol: AnyObject, Sendable {
    var outputURL: URL { get }
    func waitForStart(timeout: TimeInterval) async throws -> Date
    func waitForFinish(timeout: TimeInterval) async throws
}

@available(macOS 15.0, *)
final class NativeScreenRecordingSegment: NSObject,
    SCRecordingOutputDelegate, NativeScreenRecordingSegmentProtocol, @unchecked Sendable {
    let outputURL: URL
    private let videoCodecType: AVVideoCodecType
    lazy var recordingOutput: SCRecordingOutput = {
        let configuration = SCRecordingOutputConfiguration()
        configuration.outputURL = outputURL
        configuration.outputFileType = .mp4
        configuration.videoCodecType = videoCodecType
        return SCRecordingOutput(configuration: configuration, delegate: self)
    }()

    private let lock = NSLock()
    private var startResult: Result<Date, any Error>?
    private var finishResult: Result<Void, any Error>?
    private var startWaiters: [UUID: CheckedContinuation<Date, any Error>] = [:]
    private var finishWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private let onFailure: @Sendable (any Error) -> Void


    init(
        outputURL: URL,
        codec: CaptureCodec,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) {
        self.outputURL = outputURL
        videoCodecType = NativeScreenRecordingBackendPolicy.videoCodecType(for: codec) ?? .h264
        self.onFailure = onFailure
        super.init()
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        resolveStart(.success(Date()))
    }

    func recordingOutput(
        _ recordingOutput: SCRecordingOutput,
        didFailWithError error: any Error
    ) {
        resolveStart(.failure(error))
        resolveFinish(.failure(error))
        onFailure(error)
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        resolveFinish(.success(()))
    }

    func waitForStart(timeout: TimeInterval) async throws -> Date {
        try await withThrowingTaskGroup(of: Date.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await self.awaitStart() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ScreenRecorderError.noFrames
            }
            let result = try await group.next() ?? Date()
            return result
        }
    }

    func waitForFinish(timeout: TimeInterval) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await self.awaitFinish() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ScreenRecorderError.recordingFailed("苹果原生录制没有按时完成文件写入")
            }
            _ = try await group.next()
        }
    }

    private func awaitStart() async throws -> Date {
        // A task-group timeout also waits for its losing child. Removing that
        // child's waiter is what makes the timeout an actual bounded wait.
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let startResult {
                    lock.unlock()
                    continuation.resume(with: startResult)
                } else if Task<Never, Never>.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    startWaiters[waiterID] = continuation
                    lock.unlock()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelStartWaiter(waiterID)
        }
    }

    private func awaitFinish() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let finishResult {
                    lock.unlock()
                    continuation.resume(with: finishResult)
                } else if Task<Never, Never>.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    finishWaiters[waiterID] = continuation
                    lock.unlock()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelFinishWaiter(waiterID)
        }
    }

    private func cancelStartWaiter(_ waiterID: UUID) {
        lock.lock()
        let continuation = startWaiters.removeValue(forKey: waiterID)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    private func cancelFinishWaiter(_ waiterID: UUID) {
        lock.lock()
        let continuation = finishWaiters.removeValue(forKey: waiterID)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    private func resolveStart(_ result: Result<Date, any Error>) {
        lock.lock()
        guard startResult == nil else {
            lock.unlock()
            return
        }
        startResult = result
        let waiters = Array(startWaiters.values)
        startWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume(with: result) }
    }

    private func resolveFinish(_ result: Result<Void, any Error>) {
        lock.lock()
        guard finishResult == nil else {
            lock.unlock()
            return
        }
        finishResult = result
        let waiters = Array(finishWaiters.values)
        finishWaiters.removeAll()
        lock.unlock()
        waiters.forEach { $0.resume(with: result) }
    }
}

struct NativeScreenFirstFrame: Sendable {
    let wallTime: Date
    let hostTime: TimeInterval
}

/// A metadata-only companion to `SCRecordingOutput`.
///
/// It never retains an IOSurface and never submits a frame to another encoder.
/// Its only job is to preserve the exact first ScreenCaptureKit PTS used by
/// pointer/system-audio alignment and to keep the existing live FPS diagnosis
/// useful after the heavy custom writer has been removed from display HEVC.
@available(macOS 15.0, *)
final class NativeScreenFrameMonitor: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let target: OutputFrameRate
    private let previousMeasurement: FrameRateMeasurement?
    private let completedDuration: TimeInterval
    private var firstFrame: NativeScreenFirstFrame?
    private var firstHostTime: TimeInterval?
    private var lastObservedHostTime: TimeInterval?
    private var lastCompleteHostTime: TimeInterval?
    private var receivedFrames = 0
    private var idleFrames = 0
    private var maximumFrameInterval: TimeInterval = 0
    private var frameIntervals: [TimeInterval] = []
    private var pausedDuration: TimeInterval = 0
    private var pauseStartedAtHostTime: TimeInterval?
    private var firstFrameWaiters: [
        UUID: CheckedContinuation<NativeScreenFirstFrame, any Error>
    ] = [:]

    init(
        target: OutputFrameRate,
        previousMeasurement: FrameRateMeasurement? = nil,
        completedDuration: TimeInterval = 0,
        previousIntervals: [TimeInterval] = []
    ) {
        self.target = target
        self.previousMeasurement = previousMeasurement
        self.completedDuration = completedDuration
        self.frameIntervals = previousIntervals
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer),
              let status = ScreenCaptureFrameMetadata.status(of: sampleBuffer)
        else { return }

        let hostTime = sampleBuffer.presentationTimeStamp.seconds
        guard hostTime.isFinite else { return }

        var observedFirstFrame: NativeScreenFirstFrame?
        var waiters: [CheckedContinuation<NativeScreenFirstFrame, any Error>] = []
        lock.lock()
        guard pauseStartedAtHostTime == nil else {
            lock.unlock()
            return
        }

        switch status {
        case .complete:
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else {
                lock.unlock()
                return
            }
            if firstFrame == nil {
                let observed = NativeScreenFirstFrame(wallTime: Date(), hostTime: hostTime)
                firstFrame = observed
                firstHostTime = hostTime
                observedFirstFrame = observed
                waiters = Array(firstFrameWaiters.values)
                firstFrameWaiters.removeAll(keepingCapacity: false)
            }
            if let lastCompleteHostTime {
                let interval = hostTime - lastCompleteHostTime
                if interval.isFinite, interval > 0 {
                    maximumFrameInterval = max(maximumFrameInterval, interval)
                    frameIntervals.append(interval)
                }
            }
            lastCompleteHostTime = hostTime
            lastObservedHostTime = hostTime
            receivedFrames += 1
        case .idle:
            guard firstFrame != nil else {
                lock.unlock()
                return
            }
            lastObservedHostTime = hostTime
            idleFrames += 1
        default:
            break
        }
        lock.unlock()

        if let observedFirstFrame {
            for waiter in waiters {
                waiter.resume(returning: observedFirstFrame)
            }
        }
    }

    func waitForFirstFrame(timeout: TimeInterval) async throws -> NativeScreenFirstFrame {
        try await withThrowingTaskGroup(of: NativeScreenFirstFrame.self) { group in
            group.addTask { try await self.awaitFirstFrame() }
            group.addTask {
                try await Task.sleep(for: .seconds(max(timeout, 0)))
                throw ScreenRecorderError.noFrames
            }
            defer { group.cancelAll() }
            guard let observed = try await group.next() else {
                throw ScreenRecorderError.noFrames
            }
            return observed
        }
    }

    func setPaused(_ paused: Bool) {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        guard now.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }
        if paused {
            if pauseStartedAtHostTime == nil { pauseStartedAtHostTime = now }
        } else if let pauseStartedAtHostTime {
            pausedDuration += max(now - pauseStartedAtHostTime, 0)
            self.pauseStartedAtHostTime = nil
            lastCompleteHostTime = nil
        }
    }

    func measurement() -> FrameRateMeasurement? {
        lock.lock()
        defer { lock.unlock() }
        guard let firstHostTime,
              let lastObservedHostTime,
              receivedFrames > 0 else { return nil }
        let elapsed = max(lastObservedHostTime - firstHostTime - pausedDuration, 0)
        return FrameRateMeasurement(
            target: target,
            receivedFrames: receivedFrames + (previousMeasurement?.receivedFrames ?? 0),
            deliveredFrames: receivedFrames + (previousMeasurement?.deliveredFrames ?? 0),
            idleFrames: idleFrames + (previousMeasurement?.idleFrames ?? 0),
            elapsed: completedDuration + elapsed,
            maxFrameInterval: max(maximumFrameInterval, previousMeasurement?.maxFrameInterval ?? 0)
        )
    }

    /// Hands accumulated frame intervals to the next monitor after a pause or
    /// stream rebuild so stop diagnostics cover every recorded segment.
    func takeFrameIntervals() -> [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        let taken = frameIntervals
        frameIntervals.removeAll(keepingCapacity: false)
        return taken
    }

    /// Consumes the live frame-interval buffer on stop so finalization gets
    /// full `FrameIntervalDiagnostics` in memory without reopening and scanning
    /// every sample of a multi-GB recording file on disk.
    func finalMeasurement() -> FrameRateMeasurement? {
        lock.lock()
        guard let firstHostTime,
              let lastObservedHostTime,
              receivedFrames > 0 else {
            lock.unlock()
            return nil
        }
        let elapsed = max(lastObservedHostTime - firstHostTime - pausedDuration, 0)
        let totalReceived = receivedFrames + (previousMeasurement?.receivedFrames ?? 0)
        let totalIdle = idleFrames + (previousMeasurement?.idleFrames ?? 0)
        let totalElapsed = completedDuration + elapsed
        let maxInterval = max(maximumFrameInterval, previousMeasurement?.maxFrameInterval ?? 0)
        var intervals = frameIntervals
        frameIntervals.removeAll(keepingCapacity: false)
        lock.unlock()

        guard totalElapsed.isFinite, totalElapsed > 0 else { return nil }
        let diagnostics: FrameIntervalDiagnostics = intervals.isEmpty
            ? .empty
            : FrameIntervalDiagnostics(consuming: &intervals)
        return FrameRateMeasurement(
            target: target,
            receivedFrames: totalReceived,
            deliveredFrames: totalReceived,
            idleFrames: totalIdle,
            elapsed: totalElapsed,
            maxFrameInterval: max(maxInterval, diagnostics.maximum),
            intervalDiagnostics: diagnostics
        )
    }

    private func awaitFirstFrame() async throws -> NativeScreenFirstFrame {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let firstFrame {
                    lock.unlock()
                    continuation.resume(returning: firstFrame)
                } else if Task<Never, Never>.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    firstFrameWaiters[waiterID] = continuation
                    lock.unlock()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelFirstFrameWaiter(waiterID)
        }
    }

    private func cancelFirstFrameWaiter(_ waiterID: UUID) {
        lock.lock()
        let continuation = firstFrameWaiters.removeValue(forKey: waiterID)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

}

struct NativeSystemAudioCaptureResult: Sendable {
    let outputURL: URL
    /// First audio PTS on the video's pause-free host clock. Even if audio
    /// first appears after a pause, the mux preserves only actual lead/lag.
    let startOnVideoClock: TimeInterval
    let diagnostics: AudioCaptureDiagnostics

    var droppedSampleCount: Int { diagnostics.totalDroppedSampleBuffers }
}

/// Audio-only companion for `SCRecordingOutput`.
///
/// REC-001/REC-002/REC-004: system audio must not force desktop frames back
/// through a second 4K encoder. Keeping this writer audio-only makes its load
/// negligible, while raw host-clock PTS and pause compensation preserve A/V
/// alignment when the AAC track is later muxed into the native video file.
final class NativeSystemAudioCaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    fileprivate static let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "native-system-audio"
    )
    private static let finishWritingTimeout: TimeInterval = 15

    let outputURL: URL

    private let writer: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let writerQueue = DispatchQueue(
        label: "cn.laogou.dogsc.native-system-audio-writer",
        qos: .userInitiated
    )
    private let ingress = NativeAudioPendingSampleGate(limit: 32)
    private var hasStartedSession = false
    private var isFinishing = false
    private var finishTimeoutWorkItem: DispatchWorkItem?
    private var isPaused = false
    private var isAwaitingResumeSample = false
    private var resumeUsesSharedClock = false
    private var expectedResumeRawTime: CMTime?
    private var accumulatedPauseDuration: CMTime = .zero
    private var startOnVideoClock: CMTime?
    private var lastRawPresentationTime: CMTime?
    private var lastRawDuration: CMTime = .zero
    private var lastAdjustedPresentationTime: CMTime?
    private var audioNormalizer: RealtimeAudioSampleNormalizer?
    private var expectedFormatDescription: CMFormatDescription? { audioNormalizer?.description }
    private var receivedSampleBufferCount = 0
    private var appendedSampleBufferCount = 0
    private var writerBackpressureDrops = 0
    private var invalidTimestampDrops = 0
    private var nonMonotonicTimestampDrops = 0
    private var formatChangeDrops = 0
    private var otherDrops = 0
    private var firstDiagnosticRawTime: TimeInterval?
    private var lastDiagnosticRawTime: TimeInterval?
    private var maximumDiagnosticSampleInterval: TimeInterval = 0
    private var skipsNextDiagnosticSampleInterval = false
    private var terminalError: (any Error)?

    init(outputURL: URL) throws {
        self.outputURL = outputURL
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: RealtimeAACWriterSettings.stereo48k
        )
        audioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(audioInput) else {
            throw ScreenRecorderError.cannotCreateWriter
        }
        writer.add(audioInput)
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .audio else { return }
        append(sampleBuffer: sampleBuffer)
    }

    /// Accepts either a ScreenCaptureKit audio sample or a PCM sample copied
    /// from a Core Audio process tap. The writer and pause/mux clock stay shared
    /// so switching the capture source does not create a second timing model.
    func append(sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer) else {
            ingress.recordInvalid()
            return
        }
        guard ingress.claim() else { return }
        let retained = NativeAudioRetainedSampleBuffer(value: sampleBuffer)
        writerQueue.async { [self] in
            defer { ingress.complete() }
            guard !isFinishing, terminalError == nil else { return }
            append(retained.value)
        }
    }

    private func append(_ sampleBuffer: CMSampleBuffer) {
        guard !isPaused else { return }
        receivedSampleBufferCount += 1
        let rawTime = sampleBuffer.presentationTimeStamp
        guard rawTime.isNumeric else {
            invalidTimestampDrops += 1
            return
        }

        let rawSeconds = rawTime.seconds
        if let lastDiagnosticRawTime, !skipsNextDiagnosticSampleInterval {
            maximumDiagnosticSampleInterval = max(
                maximumDiagnosticSampleInterval,
                rawSeconds - lastDiagnosticRawTime
            )
        }
        firstDiagnosticRawTime = firstDiagnosticRawTime ?? rawSeconds
        lastDiagnosticRawTime = rawSeconds
        skipsNextDiagnosticSampleInterval = false

        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            formatChangeDrops += 1
            return
        }
        let normalizer = audioNormalizer ?? RealtimeAudioSampleNormalizer(
            format,
            failureMessage: "无法转换系统声音格式"
        )
        let normalizedSampleBuffer: CMSampleBuffer
        do {
            guard let normalized = try normalizer.normalize(sampleBuffer) else { return }
            normalizedSampleBuffer = normalized
        } catch {
            terminalError = ScreenRecorderError.recordingFailed(
                "系统声音格式在录制中发生变化"
            )
            formatChangeDrops += 1
            return
        }
        audioNormalizer = normalizer

        var padsResumeGap = false
        if isAwaitingResumeSample, let expectedResumeRawTime {
            if resumeUsesSharedClock {
                // A late callback may still carry a pre-resume sample. Keep
                // the shared video boundary instead of folding that delay out.
                guard rawTime >= expectedResumeRawTime else { return }
                padsResumeGap = true
            } else {
                let interruption = rawTime - expectedResumeRawTime
                if interruption.isNumeric, interruption > .zero {
                    accumulatedPauseDuration = accumulatedPauseDuration + interruption
                }
            }
            if !resumeUsesSharedClock {
                self.expectedResumeRawTime = nil
                isAwaitingResumeSample = false
            }
        }

        // A tap can deliver its very first packet only after a resume. Place
        // the track on the adjusted video clock and still start AAC at zero.
        let origin = startOnVideoClock ?? (rawTime - accumulatedPauseDuration)
        startOnVideoClock = origin
        guard let adjusted = SampleBufferTimeRetimer.retimed(
            normalizedSampleBuffer,
            subtracting: origin + accumulatedPauseDuration
        ) else {
            otherDrops += 1
            return
        }
        let adjustedTime = adjusted.presentationTimeStamp
        if padsResumeGap, let lastAdjustedPresentationTime,
           adjustedTime < lastAdjustedPresentationTime + lastRawDuration {
            return
        }
        if let lastAdjustedPresentationTime,
           adjustedTime < lastAdjustedPresentationTime {
            nonMonotonicTimestampDrops += 1
            return
        }

        if !hasStartedSession {
            guard writer.startWriting() else {
                otherDrops += 1
                terminalError = writer.error
                    ?? ScreenRecorderError.recordingFailed("系统声音编码器无法启动")
                return
            }
            writer.startSession(atSourceTime: .zero)
            hasStartedSession = true
        }
        guard writer.status != .failed else {
            otherDrops += 1
            terminalError = writer.error
                ?? ScreenRecorderError.recordingFailed("系统声音编码器已失效")
            return
        }
        guard audioInput.isReadyForMoreMediaData else {
            writerBackpressureDrops += 1
            return
        }
        var inputSample = adjusted
        if padsResumeGap, let lastAdjustedPresentationTime {
            do {
                inputSample = try SampleBufferTimeRetimer.audioResumeSample(
                    matching: adjusted,
                    from: lastAdjustedPresentationTime + lastRawDuration,
                    to: adjustedTime
                ) ?? adjusted
            } catch {
                terminalError = error
                otherDrops += 1
                return
            }
        }
        guard audioInput.append(inputSample) else {
            otherDrops += 1
            if writer.status == .failed || writer.error != nil {
                terminalError = writer.error
                    ?? ScreenRecorderError.recordingFailed("系统声音写入失败")
            }
            return
        }

        if padsResumeGap {
            expectedResumeRawTime = nil
            isAwaitingResumeSample = false
            resumeUsesSharedClock = false
        }

        lastRawPresentationTime = rawTime
        let duration = normalizedSampleBuffer.duration
        lastRawDuration = duration.isNumeric && duration > .zero ? duration : .zero
        lastAdjustedPresentationTime = adjustedTime
        appendedSampleBufferCount += 1
    }

    private func expectSharedResume(at boundary: CMTime) {
        expectedResumeRawTime = boundary
        resumeUsesSharedClock = true
        isAwaitingResumeSample = true
        skipsNextDiagnosticSampleInterval = true
    }

    /// Device PCM arrives on the pause-free video clock. Queue the boundary
    /// before the next packet so AAC preserves any remaining arrival delay,
    /// without subtracting the user pause a second time.
    func resumeRetimedAudio(at outputTime: TimeInterval) {
        guard outputTime.isFinite else { return }
        writerQueue.async { [self] in
            guard !isFinishing else { return }
            expectSharedResume(at: CMTime(seconds: outputTime, preferredTimescale: 48_000))
        }
    }

    func setPaused(_ paused: Bool, resumeTiming: RecordingResumeTiming? = nil) async {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                guard !isFinishing, isPaused != paused else {
                    continuation.resume()
                    return
                }
                if paused {
                    isPaused = true
                    resumeUsesSharedClock = false
                    skipsNextDiagnosticSampleInterval = true
                    if let lastRawPresentationTime {
                        expectedResumeRawTime = lastRawPresentationTime + lastRawDuration
                    }
                } else {
                    isPaused = false
                    if let resumeTiming {
                        accumulatedPauseDuration = SampleBufferTimeRetimer.audioPauseOffset(
                            resumeTiming.accumulatedPauseDuration, format: expectedFormatDescription
                        )
                        expectSharedResume(at: CMTime(
                            seconds: resumeTiming.hostTime,
                            preferredTimescale: 1_000_000_000
                        ))
                    } else {
                        isAwaitingResumeSample = expectedResumeRawTime != nil
                    }
                }
                continuation.resume()
            }
        }
    }

    func finish() async throws -> NativeSystemAudioCaptureResult? {
        try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [self] in
                guard !isFinishing else {
                    continuation.resume(throwing: ScreenRecorderError.recordingFailed(
                        "系统声音文件正在结束写入"
                    ))
                    return
                }
                isFinishing = true
                if let terminalError {
                    writer.cancelWriting()
                    continuation.resume(throwing: terminalError)
                    return
                }
                guard hasStartedSession,
                      let startOnVideoClock else {
                    writer.cancelWriting()
                    continuation.resume(returning: nil)
                    return
                }
                audioInput.markAsFinished()
                let resumeOnce = NativeAudioFinishResumeOnce(continuation)
                let timeoutWorkItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.finishTimeoutWorkItem = nil
                    self.writer.cancelWriting()
                    resumeOnce.resume(.failure(ScreenRecorderError.recordingFailed(
                        "系统声音文件没有在期限内完成写入"
                    )))
                }
                finishTimeoutWorkItem?.cancel()
                finishTimeoutWorkItem = timeoutWorkItem
                writer.finishWriting { [self] in
                    writerQueue.async { [self] in
                        finishTimeoutWorkItem?.cancel()
                        finishTimeoutWorkItem = nil
                        if writer.status == .completed {
                            resumeOnce.resume(.success(NativeSystemAudioCaptureResult(
                                outputURL: outputURL,
                                startOnVideoClock: startOnVideoClock.seconds,
                                diagnostics: diagnosticsLocked()
                            )))
                        } else {
                            resumeOnce.resume(.failure(
                                writer.error
                                    ?? ScreenRecorderError.recordingFailed(
                                        "系统声音文件没有完成写入"
                                    )
                            ))
                        }
                    }
                }
                writerQueue.asyncAfter(
                    deadline: .now() + Self.finishWritingTimeout,
                    execute: timeoutWorkItem
                )
            }
        }
    }

    func currentDiagnostics() async -> AudioCaptureDiagnostics? {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                continuation.resume(
                    returning: hasDiagnosticEvidenceLocked() ? diagnosticsLocked() : nil
                )
            }
        }
    }

    private func hasDiagnosticEvidenceLocked() -> Bool {
        receivedSampleBufferCount > 0
            || appendedSampleBufferCount > 0
            || ingress.droppedCount > 0
            || ingress.invalidCount > 0
    }

    private func diagnosticsLocked() -> AudioCaptureDiagnostics {
        let ingressDrops = ingress.droppedCount
        let invalidIngress = ingress.invalidCount
        let elapsed: TimeInterval
        if let firstDiagnosticRawTime, let lastDiagnosticRawTime {
            elapsed = max(
                lastDiagnosticRawTime
                    - firstDiagnosticRawTime
                    - accumulatedPauseDuration.seconds,
                0
            )
        } else {
            elapsed = 0
        }
        return AudioCaptureDiagnostics(
            receivedSampleBuffers: receivedSampleBufferCount + ingressDrops + invalidIngress,
            appendedSampleBuffers: appendedSampleBufferCount,
            ingressDrops: ingressDrops,
            writerBackpressureDrops: writerBackpressureDrops,
            invalidTimestampDrops: invalidTimestampDrops,
            nonMonotonicTimestampDrops: nonMonotonicTimestampDrops,
            formatChangeDrops: formatChangeDrops,
            otherDrops: otherDrops + invalidIngress,
            elapsed: elapsed,
            maximumSampleInterval: maximumDiagnosticSampleInterval
        )
    }

}

private final class NativeAudioPendingSampleGate: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var pending = 0
    private var dropped = 0
    private var invalid = 0

    init(limit: Int) {
        self.limit = max(limit, 1)
    }

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending < limit else {
            dropped += 1
            return false
        }
        pending += 1
        return true
    }

    func complete() {
        lock.lock()
        pending = max(pending - 1, 0)
        lock.unlock()
    }

    func recordInvalid() {
        lock.lock()
        invalid += 1
        lock.unlock()
    }

    var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }


    var invalidCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return invalid
    }
}

private struct NativeAudioRetainedSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
}

private final class NativeAudioFinishResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private let continuation: CheckedContinuation<NativeSystemAudioCaptureResult?, any Error>

    init(_ continuation: CheckedContinuation<NativeSystemAudioCaptureResult?, any Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<NativeSystemAudioCaptureResult?, any Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

@available(macOS 15.0, *)
enum NativeScreenRecordingFinalizer {
    static func sortAndRemoveDuplicatePresentationTimes(
        _ times: inout [TimeInterval]
    ) {
        times.removeAll { !$0.isFinite }
        times.sort()
        guard times.count > 1 else { return }
        var writeIndex = 1
        for readIndex in 1..<times.count where times[readIndex] != times[writeIndex - 1] {
            times[writeIndex] = times[readIndex]
            writeIndex += 1
        }
        if writeIndex < times.count {
            times.removeLast(times.count - writeIndex)
        }
    }

    static func measurement(
        at url: URL,
        target: OutputFrameRate
    ) async throws -> FrameRateMeasurement {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ScreenRecorderError.noFrames
        }
        let reader = try AVAssetReader(asset: asset)
        // Frame diagnostics need the encoded samples' timing, not their data.
        // Reference buffers avoid another read of a multi-GB recording.
        let output = AVAssetReaderSampleReferenceOutput(track: track)
        guard reader.canAdd(output) else {
            throw ScreenRecorderError.recordingFailed("无法读取苹果原生录制帧")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? ScreenRecorderError.recordingFailed("无法分析苹果原生录制")
        }

        var orderedTimes: [TimeInterval] = []
        while let sample = output.copyNextSampleBuffer() {
            let count = CMSampleBufferGetNumSamples(sample)
            if count == 1 {
                let pts = sample.presentationTimeStamp.seconds
                if pts.isFinite { orderedTimes.append(pts) }
            } else {
                for index in 0..<count {
                    var timing = CMSampleTimingInfo()
                    guard CMSampleBufferGetSampleTimingInfo(
                        sample, at: index, timingInfoOut: &timing
                    ) == noErr else {
                        throw ScreenRecorderError.recordingFailed("无法读取苹果原生录制帧")
                    }
                    let pts = timing.presentationTimeStamp.seconds
                    if pts.isFinite { orderedTimes.append(pts) }
                }
            }
        }
        guard reader.status == .completed else {
            throw reader.error ?? ScreenRecorderError.recordingFailed("无法分析苹果原生录制")
        }
        // Compressed H.264 samples can arrive from AVAssetReader in decode
        // order. Sort presentation timestamps before deriving frame gaps or B
        // frames turn into false 100ms stalls and halve the measured cadence.
        // Sort and uniquify the no-longer-needed storage in place: a long
        // native recording must not allocate a Set plus another full array at
        // the exact moment the user is waiting for finalization.
        sortAndRemoveDuplicatePresentationTimes(&orderedTimes)
        guard orderedTimes.count > 1,
              let firstPTS = orderedTimes.first,
              let lastPTS = orderedTimes.last else {
            throw ScreenRecorderError.noFrames
        }
        var intervals = zip(orderedTimes, orderedTimes.dropFirst()).compactMap {
            let interval = $1 - $0
            return interval.isFinite && interval > 0 ? interval : nil
        }
        let elapsed = lastPTS - firstPTS
        guard elapsed.isFinite, elapsed > 0 else { throw ScreenRecorderError.noFrames }
        let diagnostics = FrameIntervalDiagnostics(consuming: &intervals)
        return FrameRateMeasurement(
            target: target,
            receivedFrames: orderedTimes.count,
            deliveredFrames: orderedTimes.count,
            elapsed: elapsed,
            maxFrameInterval: diagnostics.maximum,
            intervalDiagnostics: diagnostics
        )
    }

    /// Concatenates multiple native recording segments and optionally muxes
    /// independently captured system audio in one single passthrough export pass,
    /// avoiding writing multi-GB temporary files twice on stop.
    static func concatenate(
        _ segmentURLs: [URL],
        muxingSystemAudio audio: NativeSystemAudioCaptureResult? = nil,
        videoStartedAtHostTime: TimeInterval? = nil,
        to finalURL: URL
    ) async throws {
        guard !segmentURLs.isEmpty else { throw ScreenRecorderError.noFrames }
        if segmentURLs.count == 1 && audio == nil {
            let only = segmentURLs[0].standardizedFileURL
            if only != finalURL.standardizedFileURL {
                try ExportFileTransaction.promote(temporaryURL: only, to: finalURL)
            }
            return
        }

        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ScreenRecorderError.recordingFailed("无法建立原生录制视频拼接轨")
        }
        var compositionAudio: AVMutableCompositionTrack?
        var insertionTime = CMTime.zero
        for url in segmentURLs {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration > .zero,
                  let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw ScreenRecorderError.noFrames
            }
            let range = CMTimeRange(start: .zero, duration: duration)
            try compositionVideo.insertTimeRange(range, of: video, at: insertionTime)
            if insertionTime == .zero {
                compositionVideo.preferredTransform = try await video.load(.preferredTransform)
            }
            if audio == nil,
               let segmentAudio = try await asset.loadTracks(withMediaType: .audio).first {
                if compositionAudio == nil {
                    compositionAudio = composition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                try compositionAudio?.insertTimeRange(range, of: segmentAudio, at: insertionTime)
            }
            insertionTime = insertionTime + duration
        }

        if let audio, let videoStartedAtHostTime {
            try await RecordingAudioMuxer.insertAlignedSystemAudio(
                audio,
                videoStartedAtHostTime: videoStartedAtHostTime,
                videoDuration: insertionTime,
                into: composition
            )
        }

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw ScreenRecorderError.recordingFailed("无法建立原生录制无损拼接器")
        }
        let temporaryURL = finalURL.deletingLastPathComponent().appendingPathComponent(
            ".native-merged-\(UUID().uuidString).mp4"
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        try await exporter.export(to: temporaryURL, as: .mp4)
        try ExportFileTransaction.promote(temporaryURL: temporaryURL, to: finalURL)
        for segmentURL in segmentURLs where segmentURL.standardizedFileURL != finalURL.standardizedFileURL {
            try? FileManager.default.removeItem(at: segmentURL)
        }
    }

    static func muxSystemAudio(
        _ audio: NativeSystemAudioCaptureResult,
        videoStartedAtHostTime: TimeInterval,
        into videoURL: URL
    ) async throws {
        try await RecordingAudioMuxer.muxSystemAudio(
            audio, videoStartedAtHostTime: videoStartedAtHostTime, into: videoURL)
    }
}

enum RecordingAudioMuxer {
    /// Inserts the independently captured AAC track into `composition` aligned
    /// against `videoStartedAtHostTime`, shared by single-pass multi-segment
    /// finalization and standalone post-muxing.
    static func insertAlignedSystemAudio(
        _ audio: NativeSystemAudioCaptureResult,
        videoStartedAtHostTime: TimeInterval,
        videoDuration: CMTime,
        into composition: AVMutableComposition
    ) async throws {
        let audioAsset = AVURLAsset(url: audio.outputURL)
        let audioDuration = try await audioAsset.load(.duration)
        guard videoDuration.isNumeric, videoDuration > .zero,
              audioDuration.isNumeric, audioDuration > .zero,
              let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw ScreenRecorderError.recordingFailed("原生录制的音视频轨道不完整")
        }
        guard let compositionAudio = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ScreenRecorderError.recordingFailed("无法建立原生录制音视频封装轨")
        }
        let rawOffset = audio.startOnVideoClock - videoStartedAtHostTime
        guard rawOffset.isFinite else {
            throw ScreenRecorderError.recordingFailed("系统声音与视频的主时钟无效")
        }
        let audioStartsAfterVideo = max(rawOffset, 0)
        let audioSourceStart = max(-rawOffset, 0)
        let destinationStart = CMTime(seconds: audioStartsAfterVideo, preferredTimescale: 48_000)
        let sourceStart = CMTime(seconds: audioSourceStart, preferredTimescale: 48_000)
        let maximumDuration = min(
            max(videoDuration.seconds - audioStartsAfterVideo, 0),
            max(audioDuration.seconds - audioSourceStart, 0)
        )
        guard maximumDuration > 0 else {
            throw ScreenRecorderError.recordingFailed("系统声音与视频时间范围没有重叠")
        }
        try compositionAudio.insertTimeRange(
            CMTimeRange(
                start: sourceStart,
                duration: CMTime(seconds: maximumDuration, preferredTimescale: 48_000)
            ),
            of: sourceAudio,
            at: destinationStart
        )
        let message = "muxed independent system audio offset="
            + "\(String(format: "%.4f", rawOffset))s "
            + "duration=\(String(format: "%.3f", maximumDuration))s "
            + "dropped=\(audio.droppedSampleCount)"
        NativeSystemAudioCaptureOutput.logger.notice("\(message, privacy: .public)")
    }

    /// Adds the independently captured AAC track without touching the native
    /// H.264 samples. Both timestamps come from Core Media's host clock, so a
    /// stream that starts just before/after the first native frame is trimmed or
    /// offset by the measured amount instead of being snapped to zero.
    static func muxSystemAudio(
        _ audio: NativeSystemAudioCaptureResult,
        videoStartedAtHostTime: TimeInterval,
        into videoURL: URL
    ) async throws {
        let videoAsset = AVURLAsset(url: videoURL)
        let videoDuration = try await videoAsset.load(.duration)
        guard videoDuration.isNumeric, videoDuration > .zero,
              let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw ScreenRecorderError.recordingFailed("原生录制的音视频轨道不完整")
        }

        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ScreenRecorderError.recordingFailed("无法建立原生录制音视频封装轨")
        }

        try compositionVideo.insertTimeRange(
            CMTimeRange(start: .zero, duration: videoDuration),
            of: sourceVideo,
            at: .zero
        )
        compositionVideo.preferredTransform = try await sourceVideo.load(.preferredTransform)
        try await insertAlignedSystemAudio(
            audio,
            videoStartedAtHostTime: videoStartedAtHostTime,
            videoDuration: videoDuration,
            into: composition
        )

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw ScreenRecorderError.recordingFailed("无法建立原生录制无损封装器")
        }
        let isMOV = videoURL.pathExtension.lowercased() == "mov"
        let temporaryURL = videoURL.deletingLastPathComponent().appendingPathComponent(
            ".native-av-mux-\(UUID().uuidString).\(isMOV ? "mov" : "mp4")"
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        if #available(macOS 15.0, *) {
            try await exporter.export(to: temporaryURL, as: isMOV ? .mov : .mp4)
        } else {
            exporter.outputURL = temporaryURL
            exporter.outputFileType = isMOV ? .mov : .mp4
            await exporter.export()
            guard exporter.status == .completed else {
                throw exporter.error ?? ScreenRecorderError.recordingFailed("系统声音无损封装失败")
            }
        }
        _ = try FileManager.default.replaceItemAt(videoURL, withItemAt: temporaryURL)
    }
}
