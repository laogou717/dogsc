import Accelerate
import AVFoundation
import AudioToolbox
import Foundation
import RecorderCore
import os
import VideoToolbox

final class MicrophoneRecorder: NSObject,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    private static let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "microphone-recorder"
    )
    private let session: AVCaptureSession
    private let levelOutput = AVCaptureAudioDataOutput()
    // Optional, synchronous tap on the writer clock. Never retain a capture
    // buffer for drawing, and never call back to the main thread from here.
    private let onRecordedSample: (@Sendable (CMSampleBuffer) -> Void)?
    private let sessionQueue = DispatchQueue(label: "cn.laogou.dogsc.microphone")
    private let sessionQueueKey = DispatchSpecificKey<UInt8>()

    // sessionQueue-confined state
    private var activity: CaptureActivity = .idle {
        didSet {
            let owns = activity.ownsRecordingOutput
            fastStateLock.withLock { $0.ownsRecordingOutput = owns }
        }
    }
    private var speechTap: (id: UUID, sink: AsyncStream<MicrophoneSpeechSample>.Continuation)?
    private var startContinuation: (UUID, CheckedContinuation<Void, any Error>)?
    private var stopContinuations: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var configuredDeviceUniqueID: String?
    /// Meter & timing reads originate on the main actor while audio capture and
    /// AAC appends run on `sessionQueue`. Keep lock-free/unfair-lock mirrors so
    /// the UI and sync probes never block behind `sessionQueue`.
    private let normalizedInputLevelState = OSAllocatedUnfairLock(initialState: 0.0)
    private struct FastState {
        var unexpectedStopHandler: (@MainActor (any Error) -> Void)?
        var recordingStartedAt: Date?
        var ownsRecordingOutput = false
        var firstRecordedSampleSeconds: TimeInterval?
        var recordedPauseStartedAt: TimeInterval?
        var recordedAccumulatedPause: TimeInterval = 0
    }
    private let fastStateLock = OSAllocatedUnfairLock(initialState: FastState())
    private var recordingOutputURL: URL?
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var normalizer: MicrophoneSampleNormalizer?
    private var lastAppendUptime = 0.0
    private var sessionObservers: [NSObjectProtocol] = []
    private var completedStopError: (any Error)?
    private var firstRecordedSampleTime: CMTime?
    private var firstRawPresentationTime: CMTime?
    private var lastRawPresentationTime: CMTime?
    private var lastRawDuration: CMTime = .zero
    private var lastAdjustedPresentationTime: CMTime?
    private var accumulatedRawPauseDuration: CMTime = .zero
    private var expectedResumeRawTime: CMTime?
    private var isAwaitingResumeSample = false
    private var resumeUsesSharedClock = false
    private var writerHasSamples = false
    private var droppedSamples = 0
    private var receivedSampleBuffers = 0
    private var appendedSampleBuffers = 0
    private var writerBackpressureDrops = 0
    private var invalidTimestampDrops = 0
    private var nonMonotonicTimestampDrops = 0
    private var formatChangeDrops = 0
    private var needsFormatGapPadding = false
    private var otherSampleDrops = 0
    private var firstDiagnosticHostTime: TimeInterval?
    private var lastDiagnosticHostTime: TimeInterval?
    private var maximumDiagnosticSampleInterval: TimeInterval = 0
    private var skipsNextDiagnosticSampleInterval = false
    private var lastCompletedDiagnostics: AudioCaptureDiagnostics?
    private var recordingIsPaused = false
    private var recordedPauseStartedAt: TimeInterval?
    private var recordedAccumulatedPause: TimeInterval = 0

    private let stallCheckInterval: TimeInterval
    private let stallTimeout: TimeInterval

    init(
        session: AVCaptureSession = AVCaptureSession(),
        stallCheckInterval: TimeInterval = 0.5,
        stallTimeout: TimeInterval = 2.0,
        onRecordedSample: (@Sendable (CMSampleBuffer) -> Void)? = nil
    ) {
        self.onRecordedSample = onRecordedSample
        self.session = session
        self.stallCheckInterval = max(stallCheckInterval, 0.01)
        self.stallTimeout = max(stallTimeout, 0.05)
        super.init()
        sessionQueue.setSpecific(key: sessionQueueKey, value: 1)
        levelOutput.setSampleBufferDelegate(self, queue: sessionQueue)
    }

    /// A mid-recording device disconnect (USB microphone pulled) ends the
    /// track without any explicit stop. Surface it so the app can warn the
    /// user instead of silently shipping a recording without microphone audio.
    var onUnexpectedStop: (@MainActor (any Error) -> Void)? {
        get { fastStateLock.withLock { $0.unexpectedStopHandler } }
        set { fastStateLock.withLock { $0.unexpectedStopHandler = newValue } }
    }

    var recordingStartedAt: Date? {
        fastStateLock.withLock { $0.recordingStartedAt }
    }

    func captureDiagnosticsSnapshot() async -> AudioCaptureDiagnostics? {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil {
            return currentDiagnosticsLocked() ?? lastCompletedDiagnostics
        }
        return await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                continuation.resume(
                    returning: currentDiagnosticsLocked() ?? lastCompletedDiagnostics
                )
            }
        }
    }

    func recordedSourceTime(atHostTime targetHostTime: TimeInterval) -> TimeInterval? {
        fastStateLock.withLock { state in
            guard state.ownsRecordingOutput,
                  let firstSeconds = state.firstRecordedSampleSeconds,
                  firstSeconds.isFinite else { return nil }
            var paused = state.recordedAccumulatedPause
            if let pauseStart = state.recordedPauseStartedAt,
               targetHostTime > pauseStart {
                paused += targetHostTime - pauseStart
            }
            // PRE-SYNC-004: map the microphone from its actual first sample on
            // the same host clock used by camera and ScreenCaptureKit. The old
            // `recordedDuration - callback wall time` estimate included file
            // output buffering latency and produced a different permanent trim
            // for camera and microphone.
            return max(targetHostTime - firstSeconds - paused, 0)
        }
    }

    private func syncTimingFastStateLocked() {
        let firstSeconds = firstRecordedSampleTime.flatMap {
            $0.isNumeric && $0.seconds.isFinite ? $0.seconds : nil
        }
        let pauseStart = recordedPauseStartedAt
        let accumulated = recordedAccumulatedPause
        fastStateLock.withLock {
            $0.firstRecordedSampleSeconds = firstSeconds
            $0.recordedPauseStartedAt = pauseStart
            $0.recordedAccumulatedPause = accumulated
        }
    }

    func startMonitoring(deviceUniqueID: String? = nil) async throws {
        guard await requestPermission() else {
            throw MicrophoneRecorderError.permissionDenied
        }
        try Task.checkCancellation()

        let requestID = UUID()
        let cancellation = CaptureCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                sessionQueue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        guard !activity.ownsRecordingOutput else {
                            throw MicrophoneRecorderError.recordingFailed(
                                "录制期间不能更换麦克风"
                            )
                        }
                        try configureLocked(deviceUniqueID: deviceUniqueID)
                        guard !cancellation.isCancelled else {
                            throw CancellationError()
                        }
                        activity = .livePreview(requestID)
                        if !session.isRunning { session.startRunning() }
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            cancellation.cancel()
            sessionQueue.async { [weak self] in
                self?.cancelMonitoringLocked(requestID: requestID)
            }
        }
    }

    func stopMonitoring() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                stopLiveMonitoringLocked()
                continuation.resume()
            }
        }
    }

    // A cold-start retry must stay on the selected physical input even
    // when the user picked “System Default” and the default changes.
    func releaseInputForRetry() async -> String? {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                let id = configuredDeviceUniqueID
                releaseIdleResourcesLocked()
                continuation.resume(returning: id)
            }
        }
    }

    func requestIdleResourceRelease() {
        sessionQueue.async { [self] in releaseIdleResourcesLocked() }
    }

    func releaseIdleResourcesSynchronously() {
        syncOnSessionQueue { releaseIdleResourcesLocked() }
    }

    func releaseDisconnectedDevice() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                guard !activity.ownsRecordingOutput else {
                    continuation.resume()
                    return
                }
                releaseIdleResourcesLocked()
                continuation.resume()
            }
        }
    }

    func normalizedInputLevel() -> Double {
        normalizedInputLevelState.withLock { $0 }
    }

    /// A slow recognizer may miss a buffer, but must never hold up the track writer.
    func speechSamples() -> AsyncStream<MicrophoneSpeechSample> {
        let id = UUID()
        let (stream, sink) = AsyncStream<MicrophoneSpeechSample>.makeStream(bufferingPolicy: .bufferingNewest(8))
        sink.onTermination = { [weak self] _ in
            self?.sessionQueue.async { [weak self] in
                if self?.speechTap?.id == id { self?.speechTap = nil }
            }
        }
        sessionQueue.async { [self] in
            speechTap?.sink.finish()
            speechTap = (id, sink)
        }
        return stream
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let inputLevel = Self.inputLevel(from: sampleBuffer)
            ?? Self.inputLevel(from: connection.audioChannels)
            ?? 0
        normalizedInputLevelState.withLock { $0 = inputLevel }
        if let speechTap, !recordingIsPaused {
            speechTap.sink.yield(MicrophoneSpeechSample(buffer: sampleBuffer))
        }
        receiveRecordingSample(sampleBuffer)
    }

    func receiveRecordingSample(_ sampleBuffer: CMSampleBuffer) {
        syncOnSessionQueue {
            guard activity.recordingRequestID != nil else { return }
            do {
                try appendRecordingSampleLocked(sampleBuffer)
            } catch {
                interruptRecordingLocked(error)
            }
        }
    }

    func start(to outputURL: URL, deviceUniqueID: String? = nil) async throws {
        guard await requestPermission() else {
            throw MicrophoneRecorderError.permissionDenied
        }
        try Task.checkCancellation()

        try await startReceivingSamples(to: outputURL) { [self] in
            try configureLocked(deviceUniqueID: deviceUniqueID)
            if !session.isRunning { session.startRunning() }
        }
    }

    func startReceivingSamples(to outputURL: URL, startCapture: @escaping @Sendable () throws -> Void) async throws {
        let requestID = UUID()
        let cancellation = CaptureCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                sessionQueue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        guard !activity.ownsRecordingOutput else {
                            throw MicrophoneRecorderError.recordingFailed(
                                "上一次麦克风录制尚未结束"
                            )
                        }
                        resetRecordingStateLocked(cancelWriter: true)
                        lastCompletedDiagnostics = nil
                        if FileManager.default.fileExists(atPath: outputURL.path) {
                            try FileManager.default.removeItem(at: outputURL)
                        }
                        recordingOutputURL = outputURL
                        activity = .starting(requestID)
                        startContinuation = (requestID, continuation)
                        completedStopError = nil
                        do {
                            try startCapture()
                        } catch {
                            interruptRecordingLocked(error)
                            return
                        }
                        observeSessionLocked(requestID: requestID)
                        scheduleStartTimeoutLocked(requestID: requestID)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            cancellation.cancel()
            sessionQueue.async { [weak self] in
                self?.cancelRecordingStartLocked(requestID: requestID)
            }
        }
    }

    func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    func stop() async throws {
        let waiterID = UUID()
        let cancellation = CaptureCancellationFlag()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                sessionQueue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    requestStopLocked(waiterID: waiterID, continuation: continuation)
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            cancellation.cancel()
            sessionQueue.async { [weak self] in
                self?.cancelStopWaiterLocked(waiterID: waiterID)
            }
        }
    }

    func pause() {
        sessionQueue.async { [self] in
            guard case .recording = activity, !recordingIsPaused else { return }
            recordingIsPaused = true
            resumeUsesSharedClock = false
            // A deliberate pause is not an audio delivery stall.
            skipsNextDiagnosticSampleInterval = true
            if let lastRawPresentationTime {
                expectedResumeRawTime = lastRawPresentationTime + lastRawDuration
            }
            recordedPauseStartedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            syncTimingFastStateLocked()
        }
    }

    func resume(at timing: RecordingResumeTiming? = nil) {
        sessionQueue.async { [self] in
            guard case .recording = activity, recordingIsPaused else { return }
            let resumedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            if let timing, let firstRawPresentationTime, let firstRecordedSampleTime {
                accumulatedRawPauseDuration = SampleBufferTimeRetimer.audioPauseOffset(
                    timing.accumulatedPauseDuration, format: normalizer?.description
                )
                recordedAccumulatedPause = accumulatedRawPauseDuration.seconds
                expectedResumeRawTime = firstRawPresentationTime + CMTime(
                    seconds: timing.hostTime - firstRecordedSampleTime.seconds,
                    preferredTimescale: 1_000_000_000
                )
                resumeUsesSharedClock = true
                self.recordedPauseStartedAt = nil
            } else if let recordedPauseStartedAt {
                recordedAccumulatedPause += max(resumedAt - recordedPauseStartedAt, 0)
                self.recordedPauseStartedAt = nil
            }
            syncTimingFastStateLocked()
            lastAppendUptime = ProcessInfo.processInfo.systemUptime
            recordingIsPaused = false
            isAwaitingResumeSample = expectedResumeRawTime != nil
        }
    }

    private func configureLocked(deviceUniqueID: String?) throws {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let device = try CaptureDeviceCatalog.resolveLiveDevice(
            role: .microphone,
            selectedUniqueID: deviceUniqueID
        )

        let hasConnectedInput = session.inputs
            .compactMap { ($0 as? AVCaptureDeviceInput)?.device }
            .contains { $0.uniqueID == device.uniqueID && $0.isConnected }
        let hasLevelOutput = session.outputs.contains { $0 === levelOutput }
        if configuredDeviceUniqueID == device.uniqueID,
           hasConnectedInput,
           hasLevelOutput {
            return
        }

        if session.isRunning { session.stopRunning() }
        let input = try AVCaptureDeviceInput(device: device)
        configuredDeviceUniqueID = nil
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for existingInput in session.inputs { session.removeInput(existingInput) }
        guard session.canAddInput(input) else {
            throw MicrophoneRecorderError.recordingFailed("无法配置所选麦克风")
        }
        session.addInput(input)
        if !hasLevelOutput {
            guard session.canAddOutput(levelOutput) else {
                throw MicrophoneRecorderError.recordingFailed("无法创建麦克风电平监听")
            }
            session.addOutput(levelOutput)
            if onRecordedSample != nil {
                // Narration: ask for the same PCM layout on USB and built-in
                // inputs. Preserve the device sample rate and channel count.
                levelOutput.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            }
        }
        configuredDeviceUniqueID = device.uniqueID
        resetNormalizedInputLevel()
    }

    private func requestStopLocked(
        waiterID: UUID,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        switch activity {
        case .idle, .livePreview:
            if session.isRunning { session.stopRunning() }
            activity = .idle
            resetNormalizedInputLevel()
            if let completedStopError { continuation.resume(throwing: completedStopError) }
            else { continuation.resume() }
        case let .starting(requestID):
            stopContinuations[waiterID] = continuation
            activity = .stopping(requestID)
            if let pending = startContinuation, pending.0 == requestID {
                startContinuation = nil
                pending.1.resume(throwing: CancellationError())
            }
            finishWriterLocked(requestID: requestID)
        case let .recording(requestID):
            stopContinuations[waiterID] = continuation
            activity = .stopping(requestID)
            finishWriterLocked(requestID: requestID)
        case .stopping:
            stopContinuations[waiterID] = continuation
        }
    }

    private func cancelMonitoringLocked(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard case let .livePreview(activeRequestID) = activity,
              activeRequestID == requestID else { return }
        stopLiveMonitoringLocked()
    }

    private func stopLiveMonitoringLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard case .livePreview = activity else { return }
        if session.isRunning { session.stopRunning() }
        activity = .idle
        resetNormalizedInputLevel()
    }

    private func releaseIdleResourcesLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard !activity.ownsRecordingOutput else { return }
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
        activity = .idle
        configuredDeviceUniqueID = nil
        resetNormalizedInputLevel()
        resetRecordingStateLocked(cancelWriter: true)
    }

    private func cancelRecordingStartLocked(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard activity.recordingRequestID == requestID else { return }
        if case .stopping = activity { return }
        if let pending = startContinuation, pending.0 == requestID {
            startContinuation = nil
            pending.1.resume(throwing: CancellationError())
        }
        activity = .stopping(requestID)
        finishWriterLocked(requestID: requestID)
    }

    private func cancelStopWaiterLocked(waiterID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        stopContinuations.removeValue(forKey: waiterID)?.resume(
            throwing: CancellationError()
        )
    }

    /// The metering UI and the recording file deliberately consume this same
    /// `AVCaptureAudioDataOutput` sample. The former two-output design waited
    /// for a file-output delegate and a data-output sample independently; some
    /// USB devices opened one branch without ever completing the other, leaving
    /// preparation stuck or an unfinalized M4A writing after the editor opened.
    private func appendRecordingSampleLocked(_ incoming: CMSampleBuffer) throws {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let requestID: UUID
        switch activity {
        case let .starting(id), let .recording(id):
            requestID = id
        case .idle, .livePreview, .stopping:
            return
        }
        guard !recordingIsPaused else { return }
        receivedSampleBuffers += 1
        guard incoming.isValid,
              CMSampleBufferDataIsReady(incoming) else {
            droppedSamples += 1
            otherSampleDrops += 1
            return
        }
        let rawTime = incoming.presentationTimeStamp
        guard rawTime.isNumeric else {
            droppedSamples += 1
            invalidTimestampDrops += 1
            return
        }
        if let lastRawPresentationTime, rawTime < lastRawPresentationTime {
            droppedSamples += 1
            nonMonotonicTimestampDrops += 1
            return
        }
        guard let format = incoming.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate >= 1,
              asbd.mSampleRate <= Double(Int32.max), asbd.mChannelsPerFrame > 0 else {
            droppedSamples += 1
            formatChangeDrops += 1
            needsFormatGapPadding = true
            return
        }
        let normalizer = self.normalizer ?? MicrophoneSampleNormalizer(format)
        self.normalizer = normalizer
        let sampleBuffer: CMSampleBuffer
        do {
            guard let normalized = try normalizer.normalize(incoming) else { return }
            sampleBuffer = normalized
        } catch {
            // A malformed individual packet need not end an otherwise viable take.
            if formatChangeDrops == 0 { Self.logger.error("microphone PCM conversion failed: \(error.localizedDescription, privacy: .public)") }
            droppedSamples += 1
            formatChangeDrops += 1
            needsFormatGapPadding = true
            return
        }
        let diagnosticHostTime = rawTime.seconds
        if diagnosticHostTime.isFinite {
            if let lastDiagnosticHostTime, !skipsNextDiagnosticSampleInterval {
                maximumDiagnosticSampleInterval = max(
                    maximumDiagnosticSampleInterval,
                    diagnosticHostTime - lastDiagnosticHostTime
                )
            }
            firstDiagnosticHostTime = firstDiagnosticHostTime ?? diagnosticHostTime
            lastDiagnosticHostTime = diagnosticHostTime
            skipsNextDiagnosticSampleInterval = false
        }

        var padsResumeGap = false
        if isAwaitingResumeSample, let expectedResumeRawTime {
            if resumeUsesSharedClock {
                guard rawTime >= expectedResumeRawTime else { return }
                padsResumeGap = true
            } else {
                let interruption = rawTime - expectedResumeRawTime
                if interruption.isNumeric, interruption > .zero {
                    accumulatedRawPauseDuration = accumulatedRawPauseDuration + interruption
                }
            }
            if !resumeUsesSharedClock {
                self.expectedResumeRawTime = nil
                isAwaitingResumeSample = false
            }
        }

        if writer == nil {
            try createWriterLocked(from: sampleBuffer)
        }
        guard let writer, let writerInput else {
            throw MicrophoneRecorderError.recordingFailed("麦克风编码器未就绪")
        }
        let firstRaw = firstRawPresentationTime ?? rawTime
        firstRawPresentationTime = firstRaw
        guard let adjusted = SampleBufferTimeRetimer.retimed(
            sampleBuffer,
            subtracting: firstRaw + accumulatedRawPauseDuration
        ) else {
            otherSampleDrops += 1
            throw MicrophoneRecorderError.recordingFailed("无法对齐麦克风样本时间戳")
        }
        guard writer.status == .writing else {
            throw writer.error ?? MicrophoneRecorderError.recordingFailed(
                "麦克风编码器未处于写入状态"
            )
        }
        if padsResumeGap, let lastAdjustedPresentationTime,
           adjusted.presentationTimeStamp < lastAdjustedPresentationTime + lastRawDuration {
            return
        }
        guard writerInput.isReadyForMoreMediaData else {
            droppedSamples += 1
            writerBackpressureDrops += 1
            return
        }
        var inputSample = adjusted
        if padsResumeGap || needsFormatGapPadding, let lastAdjustedPresentationTime {
            inputSample = try SampleBufferTimeRetimer.audioResumeSample(
                matching: adjusted,
                from: lastAdjustedPresentationTime + lastRawDuration,
                to: adjusted.presentationTimeStamp
            ) ?? adjusted
        }
        guard writerInput.append(inputSample) else {
            otherSampleDrops += 1
            throw writer.error ?? MicrophoneRecorderError.recordingFailed("麦克风样本写入失败")
        }

        onRecordedSample?(inputSample)

        if padsResumeGap {
            expectedResumeRawTime = nil
            isAwaitingResumeSample = false
            resumeUsesSharedClock = false
        }

        needsFormatGapPadding = false
        lastAppendUptime = ProcessInfo.processInfo.systemUptime
        writerHasSamples = true
        appendedSampleBuffers += 1
        lastRawPresentationTime = rawTime
        lastAdjustedPresentationTime = adjusted.presentationTimeStamp
        let duration = sampleBuffer.duration
        lastRawDuration = duration.isNumeric && duration > .zero ? duration : .zero

        if firstRecordedSampleTime == nil,
           let hostTime = captureSampleHostTime(sampleBuffer, session: session) {
            firstRecordedSampleTime = CMTime(
                seconds: hostTime,
                preferredTimescale: 1_000_000_000
            )
            let startedAt = Date()
            fastStateLock.withLock {
                $0.recordingStartedAt = startedAt
                $0.firstRecordedSampleSeconds = hostTime.isFinite ? hostTime : nil
            }
            if let pending = startContinuation, pending.0 == requestID {
                startContinuation = nil
                activity = .recording(requestID)
                checkWriteProgressLocked(requestID: requestID)
                pending.1.resume()
                Self.logger.notice(
                    "microphone first sample committed hostTime=\(hostTime, privacy: .public)"
                )
            }
        }
    }

    static func aacSettings(for source: AVAudioFormat) -> [String: Any] {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: source.sampleRate,
            AVNumberOfChannelsKey: source.channelCount,
        ]
        if source.channelCount > 2, let layout = source.settings[AVChannelLayoutKey] {
            settings[AVChannelLayoutKey] = layout
        }
        // Bluetooth voice input can have a much lower AAC ceiling than a
        // built-in mic. Query once for the actual format at recording start.
        if let target = AVAudioFormat(settings: settings),
           let rates = AVAudioConverter(from: source, to: target)?.applicableEncodeBitRates {
            let preferred = source.channelCount > 1 ? 192_000 : 128_000
            let supported = rates.map(\.intValue).filter { $0 > 0 }
            if let rate = supported.filter({ $0 <= preferred }).max() ?? supported.min() {
                settings[AVEncoderBitRateKey] = rate
            }
        }
        return settings
    }

    private func createWriterLocked(from sampleBuffer: CMSampleBuffer) throws {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let outputURL = recordingOutputURL,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw MicrophoneRecorderError.recordingFailed("无法读取麦克风音频格式")
        }
        let source = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        guard source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0 else {
            throw MicrophoneRecorderError.recordingFailed("无法读取麦克风音频格式")
        }
        let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: Self.aacSettings(for: source),
            sourceFormatHint: formatDescription
        )
        input.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(input) else {
            throw MicrophoneRecorderError.recordingFailed("无法创建麦克风 AAC 音轨")
        }
        assetWriter.add(input)
        guard assetWriter.startWriting() else {
            throw assetWriter.error ?? MicrophoneRecorderError.recordingFailed(
                "无法启动麦克风 AAC 编码器"
            )
        }
        assetWriter.startSession(atSourceTime: .zero)
        writer = assetWriter
        writerInput = input
        Self.logger.notice(
            "microphone writer started sampleRate=\(source.sampleRate, privacy: .public) channels=\(source.channelCount, privacy: .public)"
        )
    }

    private func finishWriterLocked(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard case let .stopping(activeRequestID) = activity,
              activeRequestID == requestID else { return }
        guard let writer, let writerInput, writerHasSamples else {
            completeStopLocked(requestID: requestID, result: .success(()))
            return
        }
        guard writer.status == .writing else {
            completeStopLocked(requestID: requestID, result: .failure(writer.error
                ?? MicrophoneRecorderError.recordingFailed("麦克风文件没有完成封装")))
            return
        }
        writerInput.markAsFinished()
        scheduleStopTimeoutLocked(requestID: requestID)
        writer.finishWriting { [weak self] in
            self?.sessionQueue.async { [weak self] in
                guard let self else { return }
                guard case .stopping(requestID) = self.activity else { return }
                guard let completedWriter = self.writer else {
                    self.completeStopLocked(
                        requestID: requestID,
                        result: .failure(MicrophoneRecorderError.recordingFailed(
                            "麦克风编码器在封装期间已释放"
                        ))
                    )
                    return
                }
                if completedWriter.status == .completed {
                    Self.logger.notice(
                        "microphone writer completed droppedSamples=\(self.droppedSamples, privacy: .public)"
                    )
                    self.completeStopLocked(requestID: requestID, result: .success(()))
                } else {
                    self.completeStopLocked(
                        requestID: requestID,
                        result: .failure(completedWriter.error ?? MicrophoneRecorderError.recordingFailed(
                            "麦克风文件没有完成封装"
                        ))
                    )
                }
            }
        }
    }

    private func completeStopLocked(
        requestID: UUID,
        result: Result<Void, any Error>
    ) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard case let .stopping(activeRequestID) = activity,
              activeRequestID == requestID else { return }
        if session.isRunning { session.stopRunning() }
        let pendingStops = Array(stopContinuations.values)
        stopContinuations.removeAll()
        if let completed = currentDiagnosticsLocked() {
            lastCompletedDiagnostics = completed
        }
        activity = .idle
        resetNormalizedInputLevel()
        resetRecordingStateLocked(cancelWriter: false)
        switch result {
        case .success:
            pendingStops.forEach { $0.resume() }
        case let .failure(error):
            completedStopError = error
            pendingStops.forEach { $0.resume(throwing: error) }
        }
    }

    private func interruptRecordingLocked(_ error: any Error) {
        guard let requestID = activity.recordingRequestID else { return }
        if case .stopping = activity { return }
        let wasRecording = activity.isRecording
        activity = .stopping(requestID)
        if let pending = startContinuation {
            startContinuation = nil
            pending.1.resume(throwing: error)
        }
        if wasRecording, let handler = fastStateLock.withLock({ $0.unexpectedStopHandler }) {
            Task { @MainActor in handler(error) }
        }
        // A disconnected input does not invalidate samples already accepted
        // by the writer. Manual stop and interruption share the same finalizer.
        finishWriterLocked(requestID: requestID)
    }

    private func observeSessionLocked(requestID: UUID) {
        let center = NotificationCenter.default
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.didStopRunningNotification] {
            sessionObservers.append(center.addObserver(forName: name, object: session, queue: nil) { [weak self] event in
                let error = event.userInfo?[AVCaptureSessionErrorKey] as? NSError
                self?.sessionQueue.async { [weak self] in
                    guard let self, activity.recordingRequestID == requestID else { return }
                    interruptRecordingLocked(error ?? MicrophoneRecorderError.recordingFailed("麦克风采集已停止"))
                }
            })
        }
        sessionObservers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil, queue: nil) { [weak self] event in
            guard let id = (event.object as? AVCaptureDevice)?.uniqueID else { return }
            self?.sessionQueue.async { [weak self] in
                guard let self, activity.recordingRequestID == requestID, configuredDeviceUniqueID == id else { return }
                interruptRecordingLocked(MicrophoneRecorderError.recordingFailed("麦克风设备已断开"))
            }
        })
    }

    private func checkWriteProgressLocked(requestID: UUID) {
        sessionQueue.asyncAfter(deadline: .now() + stallCheckInterval) { [weak self] in
            guard let self, case .recording(requestID) = activity else { return }
            if !recordingIsPaused, ProcessInfo.processInfo.systemUptime - lastAppendUptime >= stallTimeout {
                interruptRecordingLocked(MicrophoneRecorderError.recordingFailed("麦克风已连续两秒没有写入音频"))
                return
            }
            checkWriteProgressLocked(requestID: requestID)
        }
    }

    private func resetRecordingStateLocked(cancelWriter: Bool) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        if cancelWriter,
           let writer,
           writer.status == .unknown || writer.status == .writing {
            writer.cancelWriting()
        }
        writer = nil
        writerInput = nil
        normalizer = nil
        sessionObservers.forEach(NotificationCenter.default.removeObserver)
        sessionObservers.removeAll()
        recordingOutputURL = nil
        firstRecordedSampleTime = nil
        firstRawPresentationTime = nil
        lastRawPresentationTime = nil
        lastRawDuration = .zero
        lastAdjustedPresentationTime = nil
        accumulatedRawPauseDuration = .zero
        resumeUsesSharedClock = false
        expectedResumeRawTime = nil
        isAwaitingResumeSample = false
        writerHasSamples = false
        droppedSamples = 0
        receivedSampleBuffers = 0
        appendedSampleBuffers = 0
        writerBackpressureDrops = 0
        invalidTimestampDrops = 0
        nonMonotonicTimestampDrops = 0
        formatChangeDrops = 0
        needsFormatGapPadding = false
        otherSampleDrops = 0
        firstDiagnosticHostTime = nil
        lastDiagnosticHostTime = nil
        maximumDiagnosticSampleInterval = 0
        skipsNextDiagnosticSampleInterval = false
        recordingIsPaused = false
        recordedPauseStartedAt = nil
        recordedAccumulatedPause = 0
        fastStateLock.withLock {
            $0.recordingStartedAt = nil
            $0.firstRecordedSampleSeconds = nil
            $0.recordedPauseStartedAt = nil
            $0.recordedAccumulatedPause = 0
        }
    }

    private func resetNormalizedInputLevel() {
        normalizedInputLevelState.withLock { $0 = 0 }
    }

    private func currentDiagnosticsLocked() -> AudioCaptureDiagnostics? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard receivedSampleBuffers > 0 || appendedSampleBuffers > 0 else { return nil }
        let elapsed: TimeInterval
        if let firstDiagnosticHostTime, let lastDiagnosticHostTime {
            elapsed = max(
                lastDiagnosticHostTime
                    - firstDiagnosticHostTime
                    - recordedAccumulatedPause,
                0
            )
        } else {
            elapsed = 0
        }
        return AudioCaptureDiagnostics(
            receivedSampleBuffers: receivedSampleBuffers,
            appendedSampleBuffers: appendedSampleBuffers,
            writerBackpressureDrops: writerBackpressureDrops,
            invalidTimestampDrops: invalidTimestampDrops,
            nonMonotonicTimestampDrops: nonMonotonicTimestampDrops,
            formatChangeDrops: formatChangeDrops,
            otherDrops: otherSampleDrops,
            elapsed: elapsed,
            maximumSampleInterval: maximumDiagnosticSampleInterval
        )
    }

    private func scheduleStartTimeoutLocked(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        sessionQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self,
                  case let .starting(activeRequestID) = activity,
                  activeRequestID == requestID,
                  let pending = startContinuation,
                  pending.0 == requestID else { return }
            startContinuation = nil
            pending.1.resume(
                throwing: MicrophoneRecorderError.recordingFailed(
                    "5 秒内没有收到并写入首个有效音频样本"
                )
            )
            activity = .idle
            if session.isRunning { session.stopRunning() }
            resetRecordingStateLocked(cancelWriter: true)
        }
    }

    private func scheduleStopTimeoutLocked(requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        sessionQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self,
                  case let .stopping(activeRequestID) = activity,
                  activeRequestID == requestID else { return }
            writer?.cancelWriting()
            completeStopLocked(
                requestID: requestID,
                result: .failure(MicrophoneRecorderError.recordingFailed(
                    "10 秒内没有完成音频文件封装"
                ))
            )
        }
    }

    private static func inputLevel(from sampleBuffer: CMSampleBuffer) -> Double? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let formatPointer = CMAudioFormatDescriptionGetStreamBasicDescription(
                formatDescription
              ),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        let format = formatPointer.pointee
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mBitsPerChannel > 0 else { return nil }

        var contiguousLength = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &contiguousLength,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == kCMBlockBufferNoErr,
        let dataPointer,
        contiguousLength > 0 else { return nil }

        let flags = format.mFormatFlags
        let bits = Int(format.mBitsPerChannel)
        let rootMeanSquare: Double
        if flags & kAudioFormatFlagIsFloat != 0, bits == 32 {
            let count = contiguousLength / MemoryLayout<Float>.size
            guard count > 0 else { return nil }
            let samples = UnsafeRawPointer(dataPointer).bindMemory(to: Float.self, capacity: count)
            var rms: Float = 0
            vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
            rootMeanSquare = Double(rms)
        } else if flags & kAudioFormatFlagIsFloat != 0, bits == 64 {
            let count = contiguousLength / MemoryLayout<Double>.size
            guard count > 0 else { return nil }
            let samples = UnsafeRawPointer(dataPointer).bindMemory(to: Double.self, capacity: count)
            var rms: Double = 0
            vDSP_rmsqvD(samples, 1, &rms, vDSP_Length(count))
            rootMeanSquare = rms
        } else if flags & kAudioFormatFlagIsSignedInteger != 0, bits == 16 {
            let count = contiguousLength / MemoryLayout<Int16>.size
            guard count > 0 else { return nil }
            let samples = UnsafeRawPointer(dataPointer).bindMemory(to: Int16.self, capacity: count)
            var sum = 0.0
            for index in 0..<count {
                let sample = Double(samples[index]) / Double(Int16.max)
                sum += sample * sample
            }
            rootMeanSquare = sqrt(max(sum / Double(count), 0))
        } else if flags & kAudioFormatFlagIsSignedInteger != 0, bits == 32 {
            let count = contiguousLength / MemoryLayout<Int32>.size
            guard count > 0 else { return nil }
            let samples = UnsafeRawPointer(dataPointer).bindMemory(to: Int32.self, capacity: count)
            var sum = 0.0
            for index in 0..<count {
                let sample = Double(samples[index]) / Double(Int32.max)
                sum += sample * sample
            }
            rootMeanSquare = sqrt(max(sum / Double(count), 0))
        } else {
            return nil
        }

        let decibels = 20 * log10(max(rootMeanSquare, 0.000_001))
        return normalizedLevel(fromDecibels: decibels)
    }

    private static func inputLevel(from channels: [AVCaptureAudioChannel]) -> Double? {
        let finiteLevels = channels
            .map { Double($0.averagePowerLevel) }
            .filter(\.isFinite)
        guard let strongestLevel = finiteLevels.max() else { return nil }
        return normalizedLevel(fromDecibels: strongestLevel)
    }

    private static func normalizedLevel(fromDecibels decibels: Double) -> Double {
        let floorLevel = -52.0
        guard decibels > floorLevel else { return 0 }
        let normalized = (decibels - floorLevel) / -floorLevel
        return min(max(pow(normalized, 0.62), 0), 1)
    }

    private func syncOnSessionQueue<T>(_ operation: () -> T) -> T {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil { return operation() }
        return sessionQueue.sync(execute: operation)
    }
}
