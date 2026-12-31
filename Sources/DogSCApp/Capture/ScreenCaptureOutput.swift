import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import RecorderCore
import ScreenCaptureKit
import VideoToolbox

actor AsyncOperationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

enum ScreenRecorderError: LocalizedError {
    case alreadyActive(RecordingRunID)
    case runNotActive(RecordingRunID)
    case permissionDenied
    case noDisplay
    case displayUnavailable(UInt32)
    case noWindow
    case unsupportedSource
    case invalidArea
    case cannotCreateWriter
    case noFrames
    case recordingFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyActive:
            return appLocalized("录制器已经绑定到另一次录制，不能重复启动。")
        case .runNotActive:
            return appLocalized("这次录制已结束或已被替换。")
        case .permissionDenied:
            return appLocalized("没有屏幕录制权限。请在系统设置中允许后重新启动。")
        case .noDisplay:
            return appLocalized("没有找到可录制的显示器。")
        case .displayUnavailable:
            return appLocalized("已选择的显示器已断开，请重新选择。")
        case .noWindow:
            return appLocalized("没有找到所选窗口，请重新选择。")
        case .unsupportedSource:
            return appLocalized("此录制源不能由屏幕录制器处理。")
        case .invalidArea:
            return appLocalized("录制区域无效，请重新选择。")
        case .cannotCreateWriter:
            return appLocalized("无法创建视频写入器。")
        case .noFrames:
            return appLocalized("没有收到可写入的视频帧。")
        case let .recordingFailed(reason):
            return String(format: appLocalized("屏幕录制写入失败：%@"), appLocalized(reason))
        }
    }
}

struct CaptureOutputTerminalEvent: @unchecked Sendable {
    let run: ScreenRecorderRunToken
    let error: any Error

    init(run: ScreenRecorderRunToken, stage: CaptureOutputTerminalStage, error: any Error) {
        self.run = run
        self.error = (error as? CaptureOutputTerminalFailure)
            ?? CaptureOutputTerminalFailure(stage: stage, underlyingError: error)
    }
}

final class PendingSampleGate: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var pending = 0
    private var dropped = 0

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

    var droppedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }
}

struct RetainedSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
}

final class CaptureOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private static let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "screen-recorder"
    )

    let outputURL: URL

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let writerQueue = DispatchQueue(
        label: "cn.laogou.dogsc.capture-writer",
        qos: .userInteractive
    )
    private let videoIngress = PendingSampleGate(limit: 8)
    private let audioIngress = PendingSampleGate(limit: 16)
    private let targetFrameRate: OutputFrameRate
    private let run: ScreenRecorderRunToken
    private let onTerminalFailure: (CaptureOutputTerminalEvent) -> Void
    private var hasStartedSession = false
    private var isFinishing = false
    private var receivedFrameCount = 0
    private var deliveredFrameCount = 0
    private var writerDroppedFrameCount = 0
    private var idleFrameCount = 0
#if DEBUG
    private var lastDiagnosticLogTime: TimeInterval = 0
    private var lastDiagnosticReceivedFrameCount = 0
    private var lastDiagnosticDeliveredFrameCount = 0
    private var lastDiagnosticIdleFrameCount = 0
    private var lastDiagnosticWriterDropCount = 0
#endif
    private var droppedAudioSampleCount = 0
    private var receivedAudioSampleBufferCount = 0
    private var appendedAudioSampleBufferCount = 0
    private var audioWriterBackpressureDrops = 0
    private var audioInvalidTimestampDrops = 0
    private var audioNonMonotonicTimestampDrops = 0
    private var audioFormatChangeDrops = 0
    private var audioOtherDrops = 0
    private var firstAudioPresentationTime: TimeInterval?
    private var lastDiagnosticAudioPresentationTime: TimeInterval?
    private var maximumAudioSampleInterval: TimeInterval = 0
    private var skipsNextAudioDiagnosticInterval = false
    private var firstReceivedVideoTime: CMTime?
    private var lastReceivedVideoTime: CMTime?
    private var lastRawVideoTime: CMTime?
    private var lastAudioPresentationTime: CMTime?
    private var audioNormalizer: RealtimeAudioSampleNormalizer?
    private var audioDegraded = false
    private var maximumFrameInterval: TimeInterval = 0
    private var frameIntervals: [TimeInterval] = []
#if DEBUG
    private var recentFrameIntervals: [TimeInterval] = []
#endif
    private var isPaused = false
    private var isAwaitingResumeVideo = false
    private var pauseStartRawVideoTime: CMTime?
    private var accumulatedPauseDuration: CMTime = .zero
    private var sessionStartRawTime: CMTime?
    private let markerTimeOffset = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

    func recordedSourceTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        markerTimeOffset.withLock { offset in
            guard let offset, hostTime.isFinite else { return nil }
            return max(hostTime - offset, 0)
        }
    }

    private func publishMarkerTimeOffset() {
        let offset = sessionStartRawTime.map { ($0 + accumulatedPauseDuration).seconds }
        markerTimeOffset.withLock { $0 = offset?.isFinite == true ? offset : nil }
    }
    private var terminalError: (any Error)?
    private var terminalState = CaptureOutputTerminalState()
    private var firstFrameWallTime: Date?
    private var captureEndWallTime: Date?
    private var pauseStartWallTime: Date?
    private var accumulatedPausedWallDuration: TimeInterval = 0
    private var firstFrameContinuation: CheckedContinuation<Date, any Error>?
    private var finishTimeoutWorkItem: DispatchWorkItem?
    private let captureColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private static let captureVideoColorProperties: [String: String] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: kCVImageBufferTransferFunction_sRGB as String,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    init(
        run: ScreenRecorderRunToken,
        outputURL: URL,
        width: Int,
        height: Int,
        frameRate: OutputFrameRate,
        codec: CaptureCodec,
        hevcQuality: Float,
        recordsSystemAudio: Bool,
        onTerminalFailure: @escaping (CaptureOutputTerminalEvent) -> Void
    ) throws {
        self.run = run
        self.outputURL = outputURL
        self.targetFrameRate = frameRate
        self.onTerminalFailure = onTerminalFailure
        writer = try AVAssetWriter(
            outputURL: outputURL,
            fileType: codec.usesMOVContainer ? .mov : .mp4
        )
        writer.movieFragmentInterval = CMTime(seconds: Double(RecordingSession.movieFragmentIntervalSeconds),
                                              preferredTimescale: 600)
        writer.initialMovieFragmentInterval = writer.movieFragmentInterval

        let settings: [String: Any]
        let bitrate: Int
        switch codec {
        case .proRes422:
            settings = [
                AVVideoCodecKey: AVVideoCodecType.proRes422,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoColorPropertiesKey: Self.captureVideoColorProperties,
            ]
            bitrate = 0
        case .hevc, .h264:
            bitrate = CaptureEncodingPolicy.videoBitrate(
                width: width,
                height: height,
                frameRate: frameRate.rawValue
            )
            let avCodec: AVVideoCodecType = codec == .hevc ? .hevc : .h264
            let profileLevel: String = codec == .hevc
                ? kVTProfileLevel_HEVC_Main_AutoLevel as String
                : AVVideoProfileLevelH264HighAutoLevel
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: frameRate.rawValue,
                AVVideoMaxKeyFrameIntervalKey: frameRate.rawValue,
                AVVideoProfileLevelKey: profileLevel,
                kVTCompressionPropertyKey_RealTime as String: true,
                AVVideoAllowFrameReorderingKey: false,
            ]
            if codec == .hevc {
                compression[
                    kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality
                        as String
                ] = false
                if #available(macOS 27.0, *) {
                    compression["ConstantQualityFactor"] = hevcQuality
                } else {
                    compression[kVTCompressionPropertyKey_Quality as String] = hevcQuality
                }
            }
            let encoderSpecification: [String: Any]
            if codec == .hevc {
                encoderSpecification = [
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
                        as String: true,
                ]
            } else {
                encoderSpecification = [
                    kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
                        as String: true,
                ]
            }
            settings = [
                AVVideoCodecKey: avCodec,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoColorPropertiesKey: Self.captureVideoColorProperties,
                AVVideoCompressionPropertiesKey: compression,
                AVVideoEncoderSpecificationKey: encoderSpecification,
            ]
        }

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = true

        if recordsSystemAudio {
            audioInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: RealtimeAACWriterSettings.stereo48k
            )
            audioInput?.expectsMediaDataInRealTime = true
        } else {
            audioInput = nil
        }

        guard writer.canAdd(videoInput) else { throw ScreenRecorderError.cannotCreateWriter }
        writer.add(videoInput)
        if let audioInput {
            guard writer.canAdd(audioInput) else {
                throw ScreenRecorderError.cannotCreateWriter
            }
            writer.add(audioInput)
        }
        let message = "capture writer started size=\(width)x\(height) "
            + "qualityTarget=\(frameRate.rawValue)fps "
            + "codec=\(codec.rawValue) "
            + "bitrate=\(bitrate) systemAudio=\(recordsSystemAudio)"
        Self.logger.notice("\(message, privacy: .public)")
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard sampleBuffer.isValid else { return }
        switch outputType {
        case .screen:
            guard videoIngress.claim() else { return }
            let receivedAt = Date()
            let retained = RetainedSampleBuffer(value: sampleBuffer)
            writerQueue.async { [self] in
                defer { videoIngress.complete() }
                guard !isFinishing, terminalError == nil else { return }
                appendVideo(retained.value, receivedAt: receivedAt)
            }
        case .audio:
            guard audioIngress.claim() else { return }
            let retained = RetainedSampleBuffer(value: sampleBuffer)
            writerQueue.async { [self] in
                defer { audioIngress.complete() }
                guard !isFinishing, terminalError == nil else { return }
                appendAudio(retained.value)
            }
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    private func appendVideo(
        _ sampleBuffer: CMSampleBuffer,
        receivedAt: Date
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        guard isCompleteScreenFrame(sampleBuffer) else {
            idleFrameCount += 1
            return
        }
        let deliveredWallTimeCandidate = firstFrameWallTime == nil ? receivedAt : nil
        let rawPresentationTime = sampleBuffer.presentationTimeStamp
        lastRawVideoTime = rawPresentationTime
        guard !isPaused else { return }

        if isAwaitingResumeVideo, let pauseStartRawVideoTime {
            let expectedNextFrame = CMTime(
                value: 1,
                timescale: CMTimeScale(targetFrameRate.rawValue)
            )
            let interruption = rawPresentationTime - pauseStartRawVideoTime - expectedNextFrame
            if interruption.isValid, interruption > .zero {
                accumulatedPauseDuration = accumulatedPauseDuration + interruption
            }
            self.pauseStartRawVideoTime = nil
            isAwaitingResumeVideo = false
            publishMarkerTimeOffset()
        }

        guard !isAwaitingResumeVideo else { return }
        let sessionStart = sessionStartRawTime ?? sampleBuffer.presentationTimeStamp
        if sessionStartRawTime == nil {
            sessionStartRawTime = sessionStart
            publishMarkerTimeOffset()
        }
        let totalOffset = accumulatedPauseDuration + sessionStart
        guard let adjustedBuffer = SampleBufferTimeRetimer.retimed(
            sampleBuffer,
            subtracting: totalOffset
        ) else { return }
        let presentationTime = adjustedBuffer.presentationTimeStamp
        if let lastReceivedVideoTime, presentationTime < lastReceivedVideoTime {
            let message = "discarding non-monotonic video PTS "
                + "\(presentationTime.seconds) < \(lastReceivedVideoTime.seconds)"
            Self.logger.notice("\(message, privacy: .public)")
            writerDroppedFrameCount += 1
            return
        }
        receivedFrameCount += 1
        if firstReceivedVideoTime == nil {
            firstReceivedVideoTime = presentationTime
        }
        if let lastReceivedVideoTime {
            let interval = CMTimeGetSeconds(presentationTime - lastReceivedVideoTime)
            if interval.isFinite, interval > 0 {
                maximumFrameInterval = max(maximumFrameInterval, interval)
                frameIntervals.append(interval)
#if DEBUG
                recentFrameIntervals.append(interval)
#endif
            }
        }
        lastReceivedVideoTime = presentationTime
        if !hasStartedSession {
            guard writer.startWriting() else {
                let error = writer.error
                    ?? ScreenRecorderError.recordingFailed("编码器无法开始写入")
                recordTerminalFailure(error, stage: .writerStart)
                return
            }
            writer.startSession(atSourceTime: presentationTime)
            hasStartedSession = true
        }

        if writer.status == .failed {
            recordTerminalFailure(
                writer.error ?? ScreenRecorderError.recordingFailed("视频编码器已失效"),
                stage: .videoAppend
            )
            return
        }
        guard videoInput.isReadyForMoreMediaData else {
            writerDroppedFrameCount += 1
            return
        }
        if let imageBuffer = CMSampleBufferGetImageBuffer(adjustedBuffer) {
            applyCaptureColorAttachments(to: imageBuffer)
        }
        if videoInput.append(adjustedBuffer) {
            deliveredFrameCount += 1
            if firstFrameWallTime == nil, let wallTime = deliveredWallTimeCandidate {
                firstFrameWallTime = wallTime
                let continuation = firstFrameContinuation
                firstFrameContinuation = nil
                continuation?.resume(returning: wallTime)
            }
        } else if writer.status == .failed || writer.error != nil {
            writerDroppedFrameCount += 1
            let frameWidth = adjustedBuffer.imageBuffer.flatMap {
                CVPixelBufferGetWidth($0)
            } ?? -1
            let frameHeight = adjustedBuffer.imageBuffer.flatMap {
                CVPixelBufferGetHeight($0)
            } ?? -1
            let message = "video append failed with writer error; "
                + "frame=\(frameWidth)x\(frameHeight) "
                + "pts=\(String(format: "%.4f", presentationTime.seconds)) "
                + "writerStatus=\(writer.status.rawValue)"
            Self.logger.error("\(message, privacy: .public)")
            recordTerminalFailure(
                writer.error ?? ScreenRecorderError.recordingFailed("视频帧写入失败"),
                stage: .videoAppend
            )
        } else {
            writerDroppedFrameCount += 1
        }
    }

    private func isCompleteScreenFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        ScreenCaptureFrameMetadata.status(of: sampleBuffer) == .complete
    }

    private func applyCaptureColorAttachments(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
        if let colorSpace = captureColorSpace {
            CVBufferSetAttachment(
                pixelBuffer,
                kCVImageBufferCGColorSpaceKey,
                colorSpace,
                .shouldPropagate
            )
        }
    }

    private func failFirstFrameWaiter(with error: any Error) {
        guard let continuation = firstFrameContinuation else { return }
        firstFrameContinuation = nil
        continuation.resume(throwing: error)
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard !isPaused,
              hasStartedSession,
              let audioInput else { return }
        receivedAudioSampleBufferCount += 1
        guard CMSampleBufferDataIsReady(sampleBuffer) else {
            audioOtherDrops += 1
            return
        }
        if audioDegraded {
            droppedAudioSampleCount += 1
            audioOtherDrops += 1
            return
        }
        guard let sampleFormat = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            droppedAudioSampleCount += 1
            audioFormatChangeDrops += 1
            return
        }
        let normalizer = audioNormalizer ?? RealtimeAudioSampleNormalizer(
            sampleFormat,
            failureMessage: "无法转换系统声音格式"
        )
        let normalizedAudioSample: CMSampleBuffer
        do {
            guard let normalized = try normalizer.normalize(sampleBuffer) else { return }
            normalizedAudioSample = normalized
        } catch {
            let message = "system audio format changed to an unconvertible format mid-recording; "
                + "degrading audio to keep the video recording"
            Self.logger.notice("\(message, privacy: .public)")
            audioDegraded = true
            droppedAudioSampleCount += 1
            audioFormatChangeDrops += 1
            return
        }
        audioNormalizer = normalizer
        if isAwaitingResumeVideo, let pauseStartRawVideoTime {
            let expectedNextFrame = CMTime(
                value: 1,
                timescale: CMTimeScale(targetFrameRate.rawValue)
            )
            let interruption = sampleBuffer.presentationTimeStamp
                - pauseStartRawVideoTime
                - expectedNextFrame
            if interruption.isValid, interruption > .zero {
                accumulatedPauseDuration = accumulatedPauseDuration + interruption
            }
            self.pauseStartRawVideoTime = nil
            isAwaitingResumeVideo = false
            publishMarkerTimeOffset()
        }
        let rawAudioTime = sampleBuffer.presentationTimeStamp.seconds
        if rawAudioTime.isFinite {
            if let lastDiagnosticAudioPresentationTime,
               !skipsNextAudioDiagnosticInterval {
                maximumAudioSampleInterval = max(
                    maximumAudioSampleInterval,
                    rawAudioTime - lastDiagnosticAudioPresentationTime
                )
            }
            firstAudioPresentationTime = firstAudioPresentationTime ?? rawAudioTime
            lastDiagnosticAudioPresentationTime = rawAudioTime
            skipsNextAudioDiagnosticInterval = false
        } else {
            droppedAudioSampleCount += 1
            audioInvalidTimestampDrops += 1
            return
        }
        guard let sessionStartRawTime,
              let adjustedBuffer = SampleBufferTimeRetimer.retimed(
                  normalizedAudioSample,
                  subtracting: accumulatedPauseDuration + sessionStartRawTime
              )
        else {
            droppedAudioSampleCount += 1
            audioOtherDrops += 1
            return
        }
        let audioTime = adjustedBuffer.presentationTimeStamp
        if let lastAudioPresentationTime, audioTime < lastAudioPresentationTime {
            droppedAudioSampleCount += 1
            audioNonMonotonicTimestampDrops += 1
            return
        }
        if let lastReceivedVideoTime {
            let audioLag = CMTimeGetSeconds(lastReceivedVideoTime - audioTime)
            if audioLag.isFinite, audioLag > 2.0 {
                let message = "system audio clock lags video by "
                    + "\(String(format: "%.2f", audioLag))s; degrading audio "
                    + "to keep the video recording"
                Self.logger.notice("\(message, privacy: .public)")
                audioDegraded = true
                droppedAudioSampleCount += 1
                audioOtherDrops += 1
                return
            }
        }
        lastAudioPresentationTime = audioTime
        if writer.status == .failed {
            recordTerminalFailure(
                writer.error ?? ScreenRecorderError.recordingFailed("系统声音编码器已失效"),
                stage: .audioAppend
            )
            return
        }
        guard audioInput.isReadyForMoreMediaData else {
            droppedAudioSampleCount += 1
            audioWriterBackpressureDrops += 1
            return
        }
        guard audioInput.append(adjustedBuffer) else {
            if writer.status == .failed || writer.error != nil {
                let message = "audio append failed with writer error; "
                    + "pts=\(String(format: "%.4f", audioTime.seconds)) "
                    + "videoPts=\(String(format: "%.4f", lastReceivedVideoTime?.seconds ?? -1)) "
                    + "samples=\(CMSampleBufferGetNumSamples(adjustedBuffer)) "
                    + "writerStatus=\(writer.status.rawValue)"
                Self.logger.error("\(message, privacy: .public)")
                recordTerminalFailure(
                    writer.error ?? ScreenRecorderError.recordingFailed("系统声音写入失败"),
                    stage: .audioAppend
                )
            } else {
                let message = "system audio append failed; "
                    + "degrading audio to keep the video recording"
                Self.logger.notice("\(message, privacy: .public)")
                audioDegraded = true
                droppedAudioSampleCount += 1
                audioOtherDrops += 1
            }
            return
        }
        appendedAudioSampleBufferCount += 1
    }

    private func recordTerminalFailure(
        _ error: any Error,
        stage: CaptureOutputTerminalStage
    ) {
        guard terminalState.claim(stage) else { return }
        let failure = CaptureOutputTerminalFailure(stage: stage, underlyingError: error)
        terminalError = failure
        let nsError = error as NSError
        let diagnostic = nsError.userInfo[NSDebugDescriptionErrorKey] as? String ?? "—"
        let underlying = nsError.userInfo[NSUnderlyingErrorKey].map {
            String(describing: $0)
        } ?? "—"
        let message = "terminal failure stage=\(String(describing: stage)) "
            + "domain=\(nsError.domain) code=\(nsError.code) "
            + "description=\(nsError.localizedDescription) "
            + "diagnostic=\(diagnostic) underlying=\(underlying)"
        Self.logger.error("\(message, privacy: .public)")
        failFirstFrameWaiter(with: failure)
        onTerminalFailure(CaptureOutputTerminalEvent(
            run: run,
            stage: stage,
            error: failure
        ))
    }

    func setPaused(_ paused: Bool) async {
        let requestedAt = Date()
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                guard !isFinishing, isPaused != paused else {
                    continuation.resume()
                    return
                }
                if paused {
                    isPaused = true
                    markerTimeOffset.withLock { $0 = nil }
                    skipsNextAudioDiagnosticInterval = true
                    pauseStartRawVideoTime = lastRawVideoTime
                    pauseStartWallTime = requestedAt
                } else {
                    isPaused = false
                    isAwaitingResumeVideo = pauseStartRawVideoTime != nil
                    if !isAwaitingResumeVideo { publishMarkerTimeOffset() }
                    if let pauseStartWallTime {
                        accumulatedPausedWallDuration += max(
                            requestedAt.timeIntervalSince(pauseStartWallTime),
                            0
                        )
                        self.pauseStartWallTime = nil
                    }
                }
                continuation.resume()
            }
        }
    }

    private static let finishWritingTimeout: TimeInterval = 15

    func finish() async throws -> FrameRateMeasurement? {
        let requestedEndWallTime = Date()
        return try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [self] in
                guard !isFinishing else {
                    continuation.resume(
                        throwing: ScreenRecorderError.recordingFailed("录制文件正在结束写入")
                    )
                    return
                }
                isFinishing = true
                captureEndWallTime = requestedEndWallTime
                if let terminalError {
                    writer.cancelWriting()
                    continuation.resume(throwing: terminalError)
                    return
                }
                guard hasStartedSession else {
                    writer.cancelWriting()
                    continuation.resume(throwing: ScreenRecorderError.noFrames)
                    return
                }
                videoInput.markAsFinished()
                audioInput?.markAsFinished()

                let resumeOnce = FinishResumeOnce(continuation)
                let timeoutWorkItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.finishTimeoutWorkItem = nil
                    self.writer.cancelWriting()
                    resumeOnce.resume(.failure(
                        ScreenRecorderError.recordingFailed("编码器没有在期限内完成文件写入")
                    ))
                }
                finishTimeoutWorkItem?.cancel()
                finishTimeoutWorkItem = timeoutWorkItem

                writer.finishWriting { [self] in
                    writerQueue.async { [self] in
                        finishTimeoutWorkItem?.cancel()
                        finishTimeoutWorkItem = nil
                        if writer.status == .completed {
                            resumeOnce.resume(.success(
                                measurement(includeIntervalDiagnostics: true)
                            ))
                        } else {
                            resumeOnce.resume(.failure(
                                writer.error
                                    ?? ScreenRecorderError.recordingFailed("编码器没有完成文件写入")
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

    func currentMeasurement() async -> FrameRateMeasurement? {
        let requestedAt = Date()
        return await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                continuation.resume(returning: measurement(at: requestedAt))
            }
        }
    }

    func droppedAudioSamples() async -> Int {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                continuation.resume(
                    returning: droppedAudioSampleCount + audioIngress.droppedCount
                )
            }
        }
    }

    func currentAudioDiagnostics() async -> AudioCaptureDiagnostics? {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                let ingressDrops = audioIngress.droppedCount
                guard receivedAudioSampleBufferCount > 0
                        || appendedAudioSampleBufferCount > 0
                        || ingressDrops > 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let elapsed: TimeInterval
                if let firstAudioPresentationTime,
                   let lastDiagnosticAudioPresentationTime {
                    elapsed = max(
                        lastDiagnosticAudioPresentationTime
                            - firstAudioPresentationTime
                            - accumulatedPauseDuration.seconds,
                        0
                    )
                } else {
                    elapsed = 0
                }
                continuation.resume(returning: AudioCaptureDiagnostics(
                    receivedSampleBuffers: receivedAudioSampleBufferCount + ingressDrops,
                    appendedSampleBuffers: appendedAudioSampleBufferCount,
                    ingressDrops: ingressDrops,
                    writerBackpressureDrops: audioWriterBackpressureDrops,
                    invalidTimestampDrops: audioInvalidTimestampDrops,
                    nonMonotonicTimestampDrops: audioNonMonotonicTimestampDrops,
                    formatChangeDrops: audioFormatChangeDrops,
                    otherDrops: audioOtherDrops,
                    elapsed: elapsed,
                    maximumSampleInterval: maximumAudioSampleInterval
                ))
            }
        }
    }

    func currentTerminalError() async -> (any Error)? {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                continuation.resume(returning: terminalError)
            }
        }
    }

    func failStartup(with error: any Error) {
        writerQueue.async { [self] in
            guard terminalError == nil, !isFinishing else { return }
            terminalError = error
            failFirstFrameWaiter(with: error)
        }
    }

    func waitForFirstFrame(timeout: TimeInterval = 5) async throws -> Date {
        try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [self] in
                if let terminalError {
                    continuation.resume(throwing: terminalError)
                    return
                }
                if let firstFrameWallTime {
                    continuation.resume(returning: firstFrameWallTime)
                    return
                }
                guard firstFrameContinuation == nil else {
                    continuation.resume(
                        throwing: ScreenRecorderError.recordingFailed("正在等待首帧")
                    )
                    return
                }
                firstFrameContinuation = continuation
                writerQueue.asyncAfter(deadline: .now() + timeout) { [self] in
                    guard let continuation = firstFrameContinuation else { return }
                    firstFrameContinuation = nil
                    continuation.resume(throwing: ScreenRecorderError.noFrames)
                }
            }
        }
    }

    func firstFrameHostTime() async -> TimeInterval? {
        await withCheckedContinuation { continuation in
            writerQueue.async { [self] in
                let seconds = sessionStartRawTime?.seconds
                continuation.resume(
                    returning: seconds?.isFinite == true ? seconds : nil
                )
            }
        }
    }

    private func measurement(
        at wallTime: Date? = nil,
        includeIntervalDiagnostics: Bool = false
    ) -> FrameRateMeasurement? {
        guard let firstFrameWallTime else { return nil }
        let measurementEnd = captureEndWallTime ?? wallTime ?? Date()
        let activePauseDuration = pauseStartWallTime.map {
            max(measurementEnd.timeIntervalSince($0), 0)
        } ?? 0
        let elapsed = measurementEnd.timeIntervalSince(firstFrameWallTime)
            - accumulatedPausedWallDuration
            - activePauseDuration
        guard elapsed > 0, receivedFrameCount + idleFrameCount > 0 else { return nil }
        let intervalDiagnostics: FrameIntervalDiagnostics
        if includeIntervalDiagnostics {
            intervalDiagnostics = FrameIntervalDiagnostics(consuming: &frameIntervals)
        } else {
            intervalDiagnostics = .empty
        }
        let measurement = FrameRateMeasurement(
            target: targetFrameRate,
            receivedFrames: receivedFrameCount,
            deliveredFrames: deliveredFrameCount,
            writerDroppedFrames: writerDroppedFrameCount + videoIngress.droppedCount,
            idleFrames: idleFrameCount,
            elapsed: elapsed,
            maxFrameInterval: maximumFrameInterval,
            intervalDiagnostics: intervalDiagnostics
        )
        logDiagnosticIfDue(measurement)
        return measurement
    }

    private func logDiagnosticIfDue(_ measurement: FrameRateMeasurement) {
#if DEBUG
        let now = CACurrentMediaTime()
        let recentElapsed = lastDiagnosticLogTime > 0
            ? now - lastDiagnosticLogTime
            : measurement.elapsed
        guard recentElapsed >= 1.0 else { return }
        let recentReceived = measurement.receivedFrames - lastDiagnosticReceivedFrameCount
        let recentDelivered = measurement.deliveredFrames - lastDiagnosticDeliveredFrameCount
        let recentIdle = measurement.idleFrames - lastDiagnosticIdleFrameCount
        let recentWriterDrops = measurement.writerDroppedFrames - lastDiagnosticWriterDropCount
        let recentGaps = FrameIntervalDiagnostics(consuming: &recentFrameIntervals)
        recentFrameIntervals.removeAll(keepingCapacity: true)
        lastDiagnosticLogTime = now
        lastDiagnosticReceivedFrameCount = measurement.receivedFrames
        lastDiagnosticDeliveredFrameCount = measurement.deliveredFrames
        lastDiagnosticIdleFrameCount = measurement.idleFrames
        lastDiagnosticWriterDropCount = measurement.writerDroppedFrames
        let sckComplete = Double(max(recentReceived, 0)) / recentElapsed
        let idle = Double(max(recentIdle, 0)) / recentElapsed
        let delivered = Double(max(recentDelivered, 0)) / recentElapsed
        let message = "capture diagnostic: "
            + "target=\(measurement.target.rawValue)fps "
            + "recentSCKComplete=\(String(format: "%.1f", sckComplete))fps "
            + "recentIdle=\(String(format: "%.1f", idle))fps "
            + "recentDelivered=\(String(format: "%.1f", delivered))fps "
            + "recentWriterDropped=\(max(recentWriterDrops, 0)) "
            + "recentGapP95=\(String(format: "%.2f", recentGaps.p95 * 1_000))ms "
            + "recentGapP99=\(String(format: "%.2f", recentGaps.p99 * 1_000))ms "
            + "recentGapsOver33ms=\(recentGaps.over33Milliseconds) "
            + "recentLongestOver33msRun="
            + "\(recentGaps.maximumConsecutiveOver33Milliseconds)"
        Self.logger.notice("\(message, privacy: .public)")
#endif
    }
}
