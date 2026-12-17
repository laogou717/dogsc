import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import RecorderCore
import ScreenCaptureKit
import VideoToolbox

@MainActor
final class ScreenRecorder: NSObject, ObservableObject, SCStreamDelegate {
    @Published private(set) var isCapturing = false
    @Published private(set) var isPaused = false
    @Published private(set) var liveMeasurement: FrameRateMeasurement?
    @Published private(set) var lastMeasurement: FrameRateMeasurement?
    @Published private(set) var lastStopWarning: String?
    @Published private(set) var firstFrameStartedAt: Date?
    private(set) var lastSystemAudioDiagnostics: AudioCaptureDiagnostics?
    private(set) var lastStopUsedNativeRecordingOutput = false
    /// First accepted screen frame in Core Media's monotonic host clock.
    /// Pointer recording consumes this value to share the video timeline epoch.
    var firstFrameStartedAtHostTime: TimeInterval? { nativeFirstFrameHostTime }
    var onUnexpectedStop: (@MainActor (RecordingRunID, any Error) -> Void)?
    var onNativeStreamWillPause: (@MainActor (RecordingRunID) -> Void)?
    var onNativeStreamDidResume: (@MainActor (RecordingRunID, RecordingResumeTiming) -> Void)?
    var usesNativePauseSessions: Bool { usesNativeRecordingOutput }
    private let surfaceVisibilityGate = AsyncOperationGate()
    private let editorWindowRefresh = CaptureEditorWindowRefresh()
    private let maximumH264CaptureDimensions: CaptureDimensions

    private let sampleQueue = DispatchQueue(
        label: "cn.laogou.dogsc.capture",
        // ScreenCaptureKit delivery is deadline-sensitive: lowering this queue
        // to userInitiated let the desktop stay at 118.92 Hz but reduced actual
        // captured delivery to 32.21 fps. Keep only this tiny ingress callback
        // interactive; encoding and file I/O remain on the lower writer queue.
        qos: .userInteractive
    )
    private var stream: SCStream?
    private var audioStream: SCStream?
    private var captureOutput: CaptureOutput?
    private var nativeRecordingSegment: (any NativeScreenRecordingSegmentProtocol)?
    /// Stored as `AnyObject` so the recorder keeps its pre-macOS-15 deployment
    /// target while conditionally owning the macOS 15 frame monitor.
    private var nativeFrameMonitor: AnyObject?
    private var nativeCompletedSegmentURLs: [URL] = []
    private var nativeCompletedRecordingDuration: TimeInterval = 0
    private var nativeFinalOutputURL: URL?
    private var nativeRunToken: ScreenRecorderRunToken?
    private var nativeCaptureCodec: CaptureCodec?
    private struct NativeCaptureSettings {
        var filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }
    private var nativeCaptureSettings: NativeCaptureSettings?
    private var nativePausedMeasurement: FrameRateMeasurement?
    private var nativePausedFrameIntervals: [TimeInterval] = []
    private var nativeSystemAudioOutput: NativeSystemAudioCaptureOutput?
    private var coreAudioSystemAudioTap: AnyObject?
    private var nativeFirstFrameHostTime: TimeInterval?
    private var performanceActivity: NSObjectProtocol?
    private var usesNativeRecordingOutput = false
    private var requestedFrameRate: OutputFrameRate = .fps60
    private var measurementTask: Task<Void, Never>?
    private var runSafety = ScreenRecorderRunSafetyState()
    /// Auxiliary (selected-app audio) stream failure while the primary stream
    /// keeps capturing. Merged into `lastStopWarning` so the lost audio track
    /// is surfaced without ending the recording.
    private var secondaryStreamTerminalError: (any Error)?

    init(
        maximumH264CaptureDimensions: CaptureDimensions = CaptureDimensions(
            width: 4096,
            height: 2304
        )
    ) {
        self.maximumH264CaptureDimensions = maximumH264CaptureDimensions
        super.init()
    }

    func start(
        runID: RecordingRunID,
        configuration: CaptureConfiguration,
        outputURL: URL
    ) async throws {
        let run: ScreenRecorderRunToken
        switch runSafety.begin(runID) {
        case let .accepted(token):
            run = token
        case let .alreadyActive(activeRunID):
            throw ScreenRecorderError.alreadyActive(activeRunID)
        }
        do {
            try await performStart(run: run, configuration: configuration, outputURL: outputURL)
        } catch {
            await rollbackFailedStart(run: run)
            throw error
        }
    }

    private func performStart(
        run: ScreenRecorderRunToken,
        configuration: CaptureConfiguration,
        outputURL: URL
    ) async throws {
        lastSystemAudioDiagnostics = nil

        // Authorization is completed by the setup permission gate before any
        // selector or recording mask can appear. This path only consumes the
        // permission; it must never raise a second system prompt mid-flow.
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            // A confirmed window remains the same recording target when it
            // moves behind another app or to another Space. Resolve its exact
            // identity from the full catalog rather than the visible subset.
            onScreenWindowsOnly: configuration.source != .window
        )

        let filter: SCContentFilter
        let streamConfiguration = SCStreamConfiguration()
        let sourceWidth: Int
        let sourceHeight: Int
        var includedEditorWindowIDs: Set<UInt32> = []
        var sourceRect: CGRect?

        switch configuration.source {
        case .display, .area:
            let display = try preferredDisplay(
                from: content.displays,
                requestedDisplayID: configuration.displayID
            )
            let surfaceFilter = CaptureSurfaceFilter(
                content: content,
                display: display,
                configuration: configuration
            )
            filter = surfaceFilter.filter
            includedEditorWindowIDs = surfaceFilter.editorWindowIDs
            let pixelScale = max(CGFloat(filter.pointPixelScale), 1)

            if configuration.source == .area {
                guard let area = configuration.area?.constrained(),
                      area.width > 0.01,
                      area.height > 0.01 else {
                    throw ScreenRecorderError.invalidArea
                }
                let rect = CGRect(
                    x: Double(display.width) * area.x,
                    y: Double(display.height) * area.y,
                    width: Double(display.width) * area.width,
                    height: Double(display.height) * area.height
                ).integral
                sourceRect = rect
                sourceWidth = max(Int((rect.width * pixelScale).rounded()), 2)
                sourceHeight = max(Int((rect.height * pixelScale).rounded()), 2)
            } else {
                sourceWidth = max(Int((CGFloat(display.width) * pixelScale).rounded()), 2)
                sourceHeight = max(Int((CGFloat(display.height) * pixelScale).rounded()), 2)
            }

        case .window:
            guard let windowID = configuration.windowID,
                  let window = content.windows.first(where: { $0.windowID == windowID }),
                  window.owningApplication?.processID != getpid()
                    || CaptureEditorWindows.shared.includes(windowID) else {
                throw ScreenRecorderError.noWindow
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            // WindowServer can group a selected sheet with its owner, while
            // contentRect still describes just the sheet. Fit then shrinks
            // the whole group into the sheet's buffer and pads it with black.
            // SCWindow has no parent ID. Only isolate a window enclosed by a
            // larger window of the same process, so selecting the editor itself
            // can still capture its own sheets. Ignore floating overlays above it.
            if #available(macOS 14.2, *), let pid = window.owningApplication?.processID, pid > 0,
               content.windows.contains(where: { other in
                   other.windowID != windowID && other.owningApplication?.processID == pid
                       && other.isOnScreen == window.isOnScreen && other.windowLayer <= window.windowLayer
                       && other.frame != window.frame && other.frame.contains(window.frame)
               }) {
                streamConfiguration.includeChildWindows = false
            }
            let pixelScale = max(CGFloat(filter.pointPixelScale), 1)
            // The window frame is expressed in global logical points. The
            // filter owns the exact captured content rect and its point-to-pixel
            // scale, including macOS scaled display modes. Use that pair so the
            // writer surface describes captured content rather than UI geometry.
            let contentSize = filter.contentRect.size
            let logicalWidth = contentSize.width > 0 ? contentSize.width : window.frame.width
            let logicalHeight = contentSize.height > 0 ? contentSize.height : window.frame.height
            sourceWidth = max(Int((logicalWidth * pixelScale).rounded()), 2)
            sourceHeight = max(Int((logicalHeight * pixelScale).rounded()), 2)
        case .device, .cameraOnly:
            throw ScreenRecorderError.unsupportedSource
        }

        let useNativeRecordingOutput: Bool
        if #available(macOS 15.0, *) {
            useNativeRecordingOutput = NativeScreenRecordingBackendPolicy
                .canUseNativeWriter(
                    source: configuration.source,
                    codec: configuration.captureCodec,
                    requestedFramesPerSecond: configuration.captureFrameRate.rawValue,
                    nativeAPIIsAvailable: NativeScreenRecordingBackendPolicy
                        .nativeCodecIsAvailable(configuration.captureCodec)
                )
        } else {
            useNativeRecordingOutput = false
        }
        let nativeEncodedDimensions = NativeScreenRecordingBackendPolicy.captureDimensions(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            codec: configuration.captureCodec,
            legacyH264Maximum: maximumH264CaptureDimensions
        )
        let encodedDimensions = configuration.captureResolutionLimit.applying(to: nativeEncodedDimensions)
        let nativeSurfaceDimensions = NativeScreenRecordingBackendPolicy
            .streamSurfaceDimensions(
                sourceWidth: sourceWidth,
                sourceHeight: sourceHeight
            )
        let streamSurfaceDimensions = useNativeRecordingOutput
            ? configuration.captureResolutionLimit.applying(to: nativeSurfaceDimensions)
            : nativeSurfaceDimensions
        // REC-003: preserve native Retina luma/detail until the writer's one
        // explicit resize. Capture surfaces and encoded output intentionally
        // remain separate ownership boundaries.
        streamConfiguration.width = streamSurfaceDimensions.width
        streamConfiguration.height = streamSurfaceDimensions.height
        streamConfiguration.captureResolution = NativeScreenRecordingBackendPolicy
            .captureResolution(for: configuration.source)
        // Ask ScreenCaptureKit for the same hardware-native NV12 layout that
        // H.264 consumes. A 4096x2304 BGRA stream moved about 2.25 GiB/s at
        // 60 fps before encoding and visibly reduced WindowServer cadence on a
        // ProMotion display. Convert the desktop once into the same SDR sRGB
        // transfer contract used by preview/export instead of changing the
        // transfer tag after capture.
        streamConfiguration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfiguration.colorSpaceName = CGColorSpace.sRGB as CFString
        streamConfiguration.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        if #available(macOS 15.0, *) {
            // Keep capture and the writer on one explicit SDR path. This is
            // especially important on XDR/P3 displays, where an implicit HDR
            // stream later tagged as Rec.709 produces the washed-out result.
            streamConfiguration.captureDynamicRange = .SDR
        }
        streamConfiguration.scalesToFit = true
        streamConfiguration.preservesAspectRatio = true
        if let sourceRect {
            streamConfiguration.sourceRect = sourceRect
        }
        streamConfiguration.minimumFrameInterval = CaptureStreamTimingPolicy.minimumFrameInterval(
            for: configuration.source, targetFrameRate: configuration.captureFrameRate)
        // REC-001/REC-004: use SCK's bounded eight-surface pool so short
        // encoder ownership spikes do not immediately back-pressure
        // WindowServer and turn into missing desktop frames.
        streamConfiguration.queueDepth = CaptureStreamSurfacePolicy.queueDepth
        // Keep the raw recording cursor-free. Pointer positions are recorded on
        // a separate event track and rendered later, so the editor can replace,
        // resize, smooth or hide the cursor without baking it into the video.
        streamConfiguration.showsCursor = false
        // Never attach audio to the native recording stream. On this macOS
        // runtime SCRecordingOutput writes bytes but can leave startCapture()
        // suspended forever when same-stream audio is enabled.
        streamConfiguration.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: streamConfiguration, delegate: self)

        var captureOutput: CaptureOutput?
        var nativeFrameMonitor: AnyObject?
        var nativeSystemAudioOutput: NativeSystemAudioCaptureOutput?
        var coreAudioSystemAudioTap: AnyObject?
        var needsScreenCaptureKitAudioFallback = false
        if configuration.recordsSystemAudio {
            if #available(macOS 14.2, *) {
                let audioURL = outputURL.deletingLastPathComponent().appendingPathComponent(
                    ".independent-system-audio-\(UUID().uuidString).m4a"
                )
                nativeSystemAudioOutput = try NativeSystemAudioCaptureOutput(
                    outputURL: audioURL
                )
                coreAudioSystemAudioTap = try CoreAudioSystemAudioTap(
                    scope: configuration.systemAudioScope,
                    selectedApplicationBundleIdentifier:
                        configuration.selectedApplicationBundleIdentifier,
                    output: nativeSystemAudioOutput!
                )
            } else {
                needsScreenCaptureKitAudioFallback = true
            }
        }
        if useNativeRecordingOutput {
            if #available(macOS 15.0, *) {
                let segment = NativeScreenRecordingSegment(
                    outputURL: outputURL,
                    codec: configuration.captureCodec,
                    onFailure: { [weak self] error in
                        let event = CaptureOutputTerminalEvent(
                            run: run,
                            stage: .videoAppend,
                            error: error
                        )
                        Task { @MainActor [weak self] in
                            self?.handleCaptureOutputTerminal(event)
                        }
                    }
                )
                try stream.addRecordingOutput(segment.recordingOutput)
                let monitor = NativeScreenFrameMonitor(
                    target: configuration.captureFrameRate
                )
                try stream.addStreamOutput(
                    monitor,
                    type: .screen,
                    sampleHandlerQueue: sampleQueue
                )
                nativeFrameMonitor = monitor
                nativeRecordingSegment = segment
                nativeCompletedSegmentURLs = []
                nativeCompletedRecordingDuration = 0
                nativeFinalOutputURL = outputURL
                nativeRunToken = run
                nativeCaptureCodec = configuration.captureCodec
            }
        } else {
            // REC-001/REC-004/NAT-001: the 60 fps path owns the single video
            // stream and writer. Core Audio records system sound independently,
            // so no second ScreenCaptureKit display compositor competes with
            // WindowServer or the 4K VideoToolbox encoder.
            let created = try CaptureOutput(
                run: run,
                outputURL: outputURL,
                width: encodedDimensions.width,
                height: encodedDimensions.height,
                frameRate: configuration.captureFrameRate,
                codec: configuration.captureCodec,
                hevcQuality: CaptureStreamTimingPolicy.hevcQuality(source: configuration.source,
                    compactWindow: UserDefaults.standard.bool(forKey: AppPreferences.compactWindowRecordingKey)),
                recordsSystemAudio: needsScreenCaptureKitAudioFallback,
                onTerminalFailure: { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.handleCaptureOutputTerminal(event)
                    }
                }
            )
            try stream.addStreamOutput(created, type: .screen, sampleHandlerQueue: sampleQueue)
            captureOutput = created
        }

        var audioStream: SCStream?
        if needsScreenCaptureKitAudioFallback, let captureOutput {
            // 系统声音独立流：与视频流分离，避免 SCK 同流音视频采集
            // 拖累视频交付率。全部系统音频用 display 级 filter，
            // 所选 App 音频用 application 级 filter。
            let audioDisplay = try preferredDisplay(
                from: content.displays,
                requestedDisplayID: configuration.displayID
            )
            let audioFilter: SCContentFilter
            if configuration.systemAudioScope == .selectedApplication {
                guard let bundleIdentifier = configuration.selectedApplicationBundleIdentifier,
                      let application = content.applications.first(where: {
                          $0.bundleIdentifier == bundleIdentifier
                      }) else {
                    throw ScreenRecorderError.recordingFailed("没有找到所选窗口所属的 App")
                }
                audioFilter = SCContentFilter(
                    display: audioDisplay,
                    including: [application],
                    exceptingWindows: []
                )
            } else {
                audioFilter = SCContentFilter(
                    display: audioDisplay,
                    excludingWindows: []
                )
            }
            let audioConfiguration = SCStreamConfiguration()
            // REC-001/REC-004: this stream exists only to receive .audio.
            // Without an explicit low video cadence SCK still schedules a
            // second display compositor at its default rate even though no
            // .screen output is registered; the real 120 Hz A/B dropped the
            // foreground source from 60.00 to 28.80 fps. Keep the unavoidable
            // auxiliary surface tiny and refresh it only once per second while
            // the audio clock continues independently at 48 kHz.
            audioConfiguration.width = 2
            audioConfiguration.height = 2
            audioConfiguration.minimumFrameInterval = CMTime(
                value: 1,
                timescale: 1
            )
            audioConfiguration.queueDepth = 1
            audioConfiguration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            audioConfiguration.showsCursor = false
            audioConfiguration.capturesAudio = true
            audioConfiguration.sampleRate = 48_000
            audioConfiguration.channelCount = 2
            audioConfiguration.excludesCurrentProcessAudio = false
            let createdAudioStream = SCStream(
                filter: audioFilter,
                configuration: audioConfiguration,
                delegate: self
            )
            try createdAudioStream.addStreamOutput(
                captureOutput,
                type: .audio,
                sampleHandlerQueue: sampleQueue
            )
            audioStream = createdAudioStream
        }

        self.requestedFrameRate = configuration.captureFrameRate
        self.captureOutput = captureOutput
        self.nativeFrameMonitor = nativeFrameMonitor
        self.nativeSystemAudioOutput = nativeSystemAudioOutput
        self.coreAudioSystemAudioTap = coreAudioSystemAudioTap
        usesNativeRecordingOutput = useNativeRecordingOutput
        nativeCaptureSettings = useNativeRecordingOutput
            ? NativeCaptureSettings(filter: filter, configuration: streamConfiguration)
            : nil
        nativePausedMeasurement = nil
        self.stream = stream
        self.audioStream = audioStream
        guard runSafety.registerStreams(
            primary: ObjectIdentifier(stream),
            secondary: audioStream.map(ObjectIdentifier.init),
            for: run
        ) else { throw ScreenRecorderError.runNotActive(run.runID) }
        beginPerformanceActivity()
        // Start independent system audio first. Its raw samples and the first
        // accepted video frame both use Core Media's host clock, so the
        // final mux can precisely trim a short audio lead instead of losing the
        // first audible event while waiting for the first video frame.
        if #available(macOS 14.2, *),
           let tap = coreAudioSystemAudioTap as? CoreAudioSystemAudioTap {
            try tap.start()
        }
        try await stream.startCapture()
        if useNativeRecordingOutput {
            if #available(macOS 15.0, *),
               let nativeRecordingSegment,
               let monitor = nativeFrameMonitor as? NativeScreenFrameMonitor {
                // The delegate callback is only a lifecycle notification. Use
                // the first complete SCK sample for the real shared epoch so
                // system audio, pointer events and camera do not inherit a
                // callback-scheduling offset from the native writer.
                let observed = try await monitor.waitForFirstFrame(timeout: 5)
                _ = try await nativeRecordingSegment.waitForStart(timeout: 5)
                firstFrameStartedAt = observed.wallTime
                nativeFirstFrameHostTime = observed.hostTime
            } else {
                throw ScreenRecorderError.recordingFailed("苹果原生录制后端不可用")
            }
        } else if let captureOutput {
            firstFrameStartedAt = try await captureOutput.waitForFirstFrame()
            nativeFirstFrameHostTime = await captureOutput.firstFrameHostTime()
        } else {
            throw ScreenRecorderError.cannotCreateWriter
        }
        if !useNativeRecordingOutput {
            try await audioStream?.startCapture()
        }
        if let error = await captureOutput?.currentTerminalError() { throw error }
        guard runSafety.markCapturing(run) else {
            throw runSafety.terminalError(for: run.runID)
                ?? ScreenRecorderError.runNotActive(run.runID)
        }
        isCapturing = true
        isPaused = false
        liveMeasurement = nil
        lastStopWarning = nil
        lastStopUsedNativeRecordingOutput = false
        secondaryStreamTerminalError = nil
        captureSurfaceFilterLogger.notice(
            "recording filter active: requested=\(configuration.source.rawValue, privacy: .public), style=\(filter.style.rawValue), editorExceptions=\(includedEditorWindowIDs.count)"
        )
        editorWindowRefresh.start(
            runID: run.runID,
            configuration: configuration,
            appliedWindowIDs: includedEditorWindowIDs
        ) { [weak self] runID in
            guard let self else { throw CancellationError() }
            try await self.applySurfaceVisibilityUpdate(runID: runID)
        }
        measurementTask?.cancel()
        if let captureOutput {
            measurementTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self, self.isCapturing,
                          self.runSafety.activeRunID == run.runID
                    else { break }
                    self.liveMeasurement = await captureOutput.currentMeasurement()
                }
            }
        } else if #available(macOS 15.0, *) {
            measurementTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self,
                          self.isCapturing,
                          self.runSafety.activeRunID == run.runID
                    else { break }
                    if let monitor = self.nativeFrameMonitor as? NativeScreenFrameMonitor {
                        self.liveMeasurement = monitor.measurement()
                    }
                }
            }
        }
    }

    private func rollbackFailedStart(run: ScreenRecorderRunToken) async {
        editorWindowRefresh.stop(for: run.runID)
        endPerformanceActivity()
        if #available(macOS 14.2, *),
           let tap = coreAudioSystemAudioTap as? CoreAudioSystemAudioTap {
            try? tap.stop()
        }
        for (name, source) in [("rollback-system-audio", audioStream), ("rollback-screen", stream)] {
            if let source {
                try? await ScreenCaptureOperation.wait(name, timeoutMessage: appLocalized("系统录制停止确认超时，已继续保存完成写入的文件")) {
                    source.stopCapture(completionHandler: $0)
                }
            }
        }
        _ = try? await captureOutput?.finish()
        let nativeAudioURL = nativeSystemAudioOutput?.outputURL
        _ = try? await nativeSystemAudioOutput?.finish()
        if let nativeAudioURL {
            try? FileManager.default.removeItem(at: nativeAudioURL)
        }
        if #available(macOS 15.0, *) {
            try? await nativeRecordingSegment?.waitForFinish(timeout: 2)
            nativeRecordingSegment = nil
        }
        measurementTask?.cancel()
        measurementTask = nil
        stream = nil
        captureOutput = nil
        nativeFrameMonitor = nil
        audioStream = nil
        nativeSystemAudioOutput = nil
        coreAudioSystemAudioTap = nil
        nativeFirstFrameHostTime = nil
        nativeCompletedSegmentURLs = []
        nativeCompletedRecordingDuration = 0
        nativeFinalOutputURL = nil
        nativeRunToken = nil
        nativeCaptureCodec = nil
        nativeCaptureSettings = nil
        nativePausedMeasurement = nil
        usesNativeRecordingOutput = false
        isCapturing = false
        isPaused = false
        firstFrameStartedAt = nil
        _ = runSafety.end(run)
    }

    func updateSurfaceVisibility(
        runID: RecordingRunID,
        configuration: CaptureConfiguration
    ) async throws {
        let previous = editorWindowRefresh.configuration(for: runID)
        editorWindowRefresh.updateConfiguration(configuration, for: runID)
        // A native update replaces the stream. Mint its identity after entering
        // the gate so a queued change cannot target the retired predecessor.
        let update = usesNativeRecordingOutput ? nil : runSafety.makeSurfaceUpdate(for: runID)
        guard update != nil || (usesNativeRecordingOutput && isCapturing && runSafety.activeRunID == runID) else {
            throw ScreenRecorderError.runNotActive(runID)
        }
        do {
            try await applySurfaceVisibilityUpdate(runID: runID, requestedUpdate: update)
        } catch {
            let mayRestore = update.map {
                runSafety.surfaceUpdateDecision(for: $0, isCancelled: false) == .apply
            } ?? (runSafety.activeRunID == runID && isCapturing)
            if mayRestore,
               editorWindowRefresh.configuration(for: runID) == configuration,
               let previous {
                editorWindowRefresh.updateConfiguration(previous, for: runID)
            }
            throw error
        }
    }

    private func applySurfaceVisibilityUpdate(
        runID: RecordingRunID,
        requestedUpdate: ScreenRecorderSurfaceUpdateToken? = nil
    ) async throws {
        try Task.checkCancellation()
        try await withSurfaceVisibilityGate {
            try Task.checkCancellation()
            if usesNativeRecordingOutput, isCapturing, isPaused, stream == nil {
                try await refreshPausedNativeSurface(runID: runID)
                return
            }
            guard let configuration = editorWindowRefresh.configuration(for: runID),
                  let update = requestedUpdate ?? runSafety.makeSurfaceUpdate(for: runID)
            else { throw ScreenRecorderError.runNotActive(runID) }
            try ensureSurfaceUpdateMayApply(update)
            try await performSurfaceVisibilityUpdate(
                update: update,
                configuration: configuration
            )
        }
    }

    private func refreshPausedNativeSurface(runID: RecordingRunID) async throws {
        guard let configuration = editorWindowRefresh.configuration(for: runID),
              configuration.source == .display || configuration.source == .area else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        )
        try Task.checkCancellation()
        guard runSafety.activeRunID == runID, isCapturing, isPaused, stream == nil,
              nativeCaptureSettings != nil,
              editorWindowRefresh.configuration(for: runID) == configuration else {
            throw CancellationError()
        }
        let display = try preferredDisplay(
            from: content.displays, requestedDisplayID: configuration.displayID
        )
        let surfaceFilter = CaptureSurfaceFilter(
            content: content, display: display, configuration: configuration
        )
        nativeCaptureSettings?.filter = surfaceFilter.filter
        editorWindowRefresh.didApply(
            surfaceFilter.editorWindowIDs, configuration: configuration, for: runID
        )
    }

    private func withSurfaceVisibilityGate<T>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        await surfaceVisibilityGate.acquire()
        do {
            let result = try await operation()
            await surfaceVisibilityGate.release()
            return result
        } catch {
            await surfaceVisibilityGate.release()
            throw error
        }
    }

    private func performSurfaceVisibilityUpdate(
        update: ScreenRecorderSurfaceUpdateToken,
        configuration: CaptureConfiguration
    ) async throws {
        guard isCapturing,
              let stream,
              ObjectIdentifier(stream) == update.streamIdentity,
              configuration.source != .window,
              configuration.source.capturesDesktop else {
            throw ScreenRecorderError.runNotActive(update.run.runID)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        try ensureSurfaceUpdateMayApply(update)
        let display = try preferredDisplay(
            from: content.displays,
            requestedDisplayID: configuration.displayID
        )
        let surfaceFilter = CaptureSurfaceFilter(
            content: content,
            display: display,
            configuration: configuration
        )
        try ensureSurfaceUpdateMayApply(update)
        guard editorWindowRefresh.needsUpdate(
            configuration: configuration,
            windowIDs: surfaceFilter.editorWindowIDs
        ) else { return }
        let filter = surfaceFilter.filter
        if usesNativeRecordingOutput {
            guard #available(macOS 15.0, *),
                  let token = nativeRunToken,
                  let finalURL = nativeFinalOutputURL else {
                throw ScreenRecorderError.recordingFailed("苹果原生录制状态无效")
            }
            // Keep the file output attached until its stream stops. Detaching
            // it from a running stream briefly creates a sharing-only session.
            // Resume every track from the replacement's first video frame.
            try ensureSurfaceUpdateMayApply(update)
            // An unstructured task finishes this committed transition even
            // when a newer UI request cancels its caller. Stop still wins via
            // the run lifecycle; all callers retain the same operation gate.
            try await Task { @MainActor [self] in
                do {
                    try await closeNativeStream(token: token, operation: "replace-screen")
                    guard runSafety.lifecycle(for: token) == .capturing, isCapturing else {
                        throw CancellationError()
                    }
                    nativeCaptureSettings?.filter = filter
                    let timing = try await rebuildNativeStream(token: token, finalURL: finalURL)
                    await resumeNativeTracks(token: token, timing: timing)
                } catch {
                    failNativeRecording(error)
                    throw error
                }
            }.value
        } else {
            try await ScreenCaptureOperation.wait("update-filter", timeoutMessage: appLocalized("系统录制过滤器更新超时")) {
                stream.updateContentFilter(filter, completionHandler: $0)
            }
        }
        captureSurfaceFilterLogger.notice(
            "filter applied: requested=\(configuration.source.rawValue, privacy: .public), style=\(filter.style.rawValue), display=\(display.displayID), editorExceptions=\(surfaceFilter.editorWindowIDs.count)"
        )
        editorWindowRefresh.didApply(
            surfaceFilter.editorWindowIDs,
            configuration: configuration,
            for: update.run.runID
        )
    }

    private func ensureSurfaceUpdateMayApply(
        _ update: ScreenRecorderSurfaceUpdateToken
    ) throws {
        switch runSafety.surfaceUpdateDecision(
            for: update,
            isCancelled: Task.isCancelled
        ) {
        case .apply:
            return
        case .cancelled, .stale:
            throw CancellationError()
        }
    }

    /// Native pause/resume concatenates files, so use their media durations;
    /// the custom writer instead publishes its exact host-to-source offset.
    func recordedSourceTime(atHostTime hostTime: TimeInterval) -> TimeInterval? {
        guard isCapturing, !isPaused else { return nil }
        if usesNativeRecordingOutput {
            guard #available(macOS 15.0, *),
                  let segment = nativeRecordingSegment as? NativeScreenRecordingSegment else { return nil }
            let duration = segment.recordingOutput.recordedDuration.seconds
            guard duration.isFinite, duration > 0 else { return nil }
            return nativeCompletedRecordingDuration + duration
        }
        return captureOutput?.recordedSourceTime(atHostTime: hostTime)
    }

    func pause(runID: RecordingRunID) async {
        await withSurfaceVisibilityGate { await performPause(runID: runID) }
    }

    private func performPause(runID: RecordingRunID) async {
        guard runSafety.activeRunID == runID, isCapturing, !isPaused else { return }
        if usesNativeRecordingOutput {
            guard #available(macOS 15.0, *),
                  let token = nativeRunToken else { return }
            do {
                try await closeNativeStream(token: token, operation: "pause-screen")
                guard runSafety.lifecycle(for: token) == .capturing, isCapturing else { return }
                isPaused = true
            } catch {
                (nativeFrameMonitor as? NativeScreenFrameMonitor)?.setPaused(false)
                await nativeSystemAudioOutput?.setPaused(false)
                lastStopWarning = String(format: appLocalized("暂停原生录制失败：%@"), appErrorDescription(error))
                failNativeRecording(error)
            }
            return
        }
        guard let captureOutput else { return }
        await nativeSystemAudioOutput?.setPaused(true)
        await captureOutput.setPaused(true)
        guard runSafety.activeRunID == runID else { return }
        isPaused = true
    }

    @discardableResult
    func resume(runID: RecordingRunID) async -> RecordingResumeTiming? {
        await withSurfaceVisibilityGate { await performResume(runID: runID) }
    }

    private func performResume(runID: RecordingRunID) async -> RecordingResumeTiming? {
        guard runSafety.activeRunID == runID, isCapturing, isPaused else { return nil }
        if usesNativeRecordingOutput {
            guard #available(macOS 15.0, *),
                  let token = nativeRunToken,
                  let finalURL = nativeFinalOutputURL else { return nil }
            do {
                let timing = try await rebuildNativeStream(token: token, finalURL: finalURL)
                await resumeNativeTracks(token: token, timing: timing)
                guard runSafety.activeRunID == runID, isCapturing else { return nil }
                isPaused = false
                return timing
            } catch {
                lastStopWarning = String(format: appLocalized("继续原生录制失败：%@"), appErrorDescription(error))
                failNativeRecording(error)
            }
            return nil
        }
        guard let captureOutput else { return nil }
        await captureOutput.setPaused(false)
        await nativeSystemAudioOutput?.setPaused(false)
        guard runSafety.activeRunID == runID else { return nil }
        isPaused = false
        return nil
    }

    private func failNativeRecording(_ error: any Error) {
        guard let token = nativeRunToken else { return }
        if runSafety.claimTerminal(error, for: token) {
            enterTerminalState(runID: token.runID, error: error)
        }
    }

    @available(macOS 15.0, *)
    private func appendCompletedNativeSegment(_ segment: NativeScreenRecordingSegment) async throws {
        // Use the same container duration as the lossless concatenator, not
        // callback wall time or an estimate from the last delivered frame.
        let duration = try await AVURLAsset(url: segment.outputURL).load(.duration)
        guard duration.isNumeric, duration > .zero else { throw ScreenRecorderError.noFrames }
        nativeCompletedSegmentURLs.append(segment.outputURL)
        nativeCompletedRecordingDuration += duration.seconds
    }

    @available(macOS 15.0, *)
    private func closeNativeStream(token: ScreenRecorderRunToken, operation: String) async throws {
        guard let stream,
              let segment = nativeRecordingSegment as? NativeScreenRecordingSegment,
              runSafety.lifecycle(for: token) == .capturing else {
            throw ScreenRecorderError.runNotActive(token.runID)
        }
        (nativeFrameMonitor as? NativeScreenFrameMonitor)?.setPaused(true)
        onNativeStreamWillPause?(token.runID)
        await nativeSystemAudioOutput?.setPaused(true)
        runSafety.retirePrimaryStream(for: token)
        try await ScreenCaptureOperation.wait(operation, timeoutMessage: appLocalized("系统录制停止确认超时，已继续保存完成写入的文件")) {
            stream.stopCapture(completionHandler: $0)
        }
        try await segment.waitForFinish(timeout: 15)
        try await appendCompletedNativeSegment(segment)
        nativePausedMeasurement = (nativeFrameMonitor as? NativeScreenFrameMonitor)?.measurement()
        if let monitor = nativeFrameMonitor as? NativeScreenFrameMonitor {
            nativePausedFrameIntervals = monitor.takeFrameIntervals()
        }
        liveMeasurement = nativePausedMeasurement
        nativeRecordingSegment = nil
        nativeFrameMonitor = nil
        self.stream = nil
    }

    private func resumeNativeTracks(token: ScreenRecorderRunToken, timing: RecordingResumeTiming) async {
        guard runSafety.lifecycle(for: token) == .capturing, isCapturing else { return }
        await nativeSystemAudioOutput?.setPaused(false, resumeTiming: timing)
        guard runSafety.lifecycle(for: token) == .capturing, isCapturing else { return }
        onNativeStreamDidResume?(token.runID, timing)
    }

    @available(macOS 15.0, *)
    private func rebuildNativeStream(
        token: ScreenRecorderRunToken,
        finalURL: URL
    ) async throws -> RecordingResumeTiming {
        guard let settings = nativeCaptureSettings,
              let initialHostTime = nativeFirstFrameHostTime,
              stream == nil,
              runSafety.lifecycle(for: token) == .capturing else {
            throw ScreenRecorderError.runNotActive(token.runID)
        }
        let replacement = SCStream(
            filter: settings.filter, configuration: settings.configuration, delegate: self
        )
        let monitor = NativeScreenFrameMonitor(
            target: requestedFrameRate,
            previousMeasurement: nativePausedMeasurement,
            completedDuration: nativeCompletedRecordingDuration,
            previousIntervals: nativePausedFrameIntervals
        )
        nativePausedFrameIntervals = []
        let segment = makeNativeContinuationSegment(token: token, finalURL: finalURL)
        // The replacement is never started as a raw sharing-only stream.
        try replacement.addRecordingOutput(segment.recordingOutput)
        try replacement.addStreamOutput(monitor, type: .screen, sampleHandlerQueue: sampleQueue)
        guard runSafety.registerStreams(
            primary: ObjectIdentifier(replacement), secondary: nil, for: token
        ) else { throw ScreenRecorderError.runNotActive(token.runID) }
        stream = replacement
        nativeFrameMonitor = monitor
        nativeRecordingSegment = segment
        try await replacement.startCapture()
        let firstFrame = try await monitor.waitForFirstFrame(timeout: 5)
        _ = try await segment.waitForStart(timeout: 5)
        guard runSafety.lifecycle(for: token) == .capturing,
              let timing = RecordingResumeTiming(
                videoStartedAtHostTime: initialHostTime,
                resumedAtHostTime: firstFrame.hostTime,
                completedVideoDuration: nativeCompletedRecordingDuration
              ) else { throw ScreenRecorderError.runNotActive(token.runID) }
        return timing
    }

    @available(macOS 15.0, *)
    private func makeNativeContinuationSegment(
        token: ScreenRecorderRunToken,
        finalURL: URL
    ) -> NativeScreenRecordingSegment {
        let segmentURL = finalURL.deletingLastPathComponent().appendingPathComponent(
            ".native-segment-\(UUID().uuidString).mp4"
        )
        return NativeScreenRecordingSegment(
            outputURL: segmentURL,
            codec: nativeCaptureCodec ?? .h264,
            onFailure: { [weak self] error in
                let event = CaptureOutputTerminalEvent(
                    run: token, stage: .videoAppend, error: error
                )
                Task { @MainActor [weak self] in self?.handleCaptureOutputTerminal(event) }
            }
        )
    }

    func stop(runID: RecordingRunID, discarding: Bool = false) async throws -> URL? {
        guard let run = runSafety.beginStopping(runID) else {
            throw ScreenRecorderError.runNotActive(runID)
        }
        isCapturing = false
        isPaused = false
        editorWindowRefresh.stop(for: runID)
        return try await withSurfaceVisibilityGate {
            try await performStop(stream: self.stream, run: run, discarding: discarding)
        }
    }

    private func performStop(
        stream: SCStream?,
        run: ScreenRecorderRunToken,
        discarding: Bool
    ) async throws -> URL? {
        let nativeAudioTemporaryURL = nativeSystemAudioOutput?.outputURL
        let expectedNativeSystemAudio = nativeSystemAudioOutput != nil
        let nativeAudioDiagnosticsBeforeStop = await nativeSystemAudioOutput?
            .currentDiagnostics()
        if nativeSystemAudioOutput != nil {
            // Freeze audio at the same logical stop boundary as video. Samples
            // arriving while either writer drains must not extend the AAC track.
            await nativeSystemAudioOutput?.setPaused(true)
        }
        if #available(macOS 15.0, *) {
            (nativeFrameMonitor as? NativeScreenFrameMonitor)?.setPaused(true)
        }
        var streamStopError: (any Error)?
        // Close native files with their streams, including filter changes and
        // pause/resume. Only emergency recovery below may detach a writer.
        if let stream {
            do {
                try await ScreenCaptureOperation.wait("stop-screen", timeoutMessage: appLocalized("系统录制停止确认超时，已继续保存完成写入的文件")) {
                    stream.stopCapture(completionHandler: $0)
                }
            } catch {
                streamStopError = error
                if #available(macOS 15.0, *), let segment = nativeRecordingSegment as? NativeScreenRecordingSegment {
                    try? stream.removeRecordingOutput(segment.recordingOutput)
                }
            }
        }
        var nativeAudioResult: NativeSystemAudioCaptureResult?
        var nativeAudioFinishError: (any Error)?
        if let audioStream {
            do {
                try await ScreenCaptureOperation.wait("stop-system-audio", timeoutMessage: appLocalized("系统录制停止确认超时，已继续保存完成写入的文件")) {
                    audioStream.stopCapture(completionHandler: $0)
                }
            } catch {
                streamStopError = error
            }
        }
        if #available(macOS 14.2, *),
           let tap = coreAudioSystemAudioTap as? CoreAudioSystemAudioTap {
            do {
                try tap.stop()
            } catch {
                streamStopError = error
            }
        }
        if let nativeSystemAudioOutput {
            do {
                nativeAudioResult = try await nativeSystemAudioOutput.finish()
            } catch {
                nativeAudioFinishError = error
            }
        }
        lastSystemAudioDiagnostics = nativeAudioResult?.diagnostics
            ?? nativeAudioDiagnosticsBeforeStop
        lastStopUsedNativeRecordingOutput = usesNativeRecordingOutput
        measurementTask?.cancel()
        measurementTask = nil
        defer {
            self.endPerformanceActivity()
            self.stream = nil
            self.audioStream = nil
            self.captureOutput = nil
            self.nativeFrameMonitor = nil
            self.nativeSystemAudioOutput = nil
            self.coreAudioSystemAudioTap = nil
            self.nativeFirstFrameHostTime = nil
            if #available(macOS 15.0, *) {
                self.nativeRecordingSegment = nil
            }
            self.nativeCompletedSegmentURLs = []
            self.nativeCompletedRecordingDuration = 0
            self.nativeFinalOutputURL = nil
            self.nativeRunToken = nil
            self.nativeCaptureCodec = nil
            self.nativeCaptureSettings = nil
            self.nativePausedMeasurement = nil
            self.nativePausedFrameIntervals = []
            self.usesNativeRecordingOutput = false
            isCapturing = false
            isPaused = false
            firstFrameStartedAt = nil
            if let nativeAudioTemporaryURL {
                try? FileManager.default.removeItem(at: nativeAudioTemporaryURL)
            }
            _ = runSafety.end(run)
        }
        var warnings: [String] = []
        if let failure = editorWindowRefresh.failureMessage { warnings.append(failure) }
        if let streamStopError {
            warnings.append(appErrorDescription(streamStopError))
        }
        if let nativeAudioFinishError {
            warnings.append(String(format: appLocalized("系统声音文件写入失败，视频已保留：%@"), appErrorDescription(nativeAudioFinishError)))
        } else if expectedNativeSystemAudio, nativeAudioResult == nil {
            warnings.append(appLocalized("未收到可写入的系统声音样本，视频已保留"))
        }

        if usesNativeRecordingOutput {
            guard #available(macOS 15.0, *), let finalURL = nativeFinalOutputURL else {
                throw ScreenRecorderError.recordingFailed("苹果原生录制结果丢失")
            }
            if let segment = nativeRecordingSegment {
                try await segment.waitForFinish(timeout: 15)
                nativeCompletedSegmentURLs.append(segment.outputURL)
                nativeRecordingSegment = nil
            }
            recordingFinalizationLogger.notice("native screen concatenate started: segments=\(self.nativeCompletedSegmentURLs.count, privacy: .public)")
            if let nativeAudioResult, let nativeFirstFrameHostTime {
                do {
                    // Merge multi-segment concatenation and system audio muxing
                    // into one single passthrough export pass.
                    try await NativeScreenRecordingFinalizer.concatenate(
                        nativeCompletedSegmentURLs,
                        muxingSystemAudio: nativeAudioResult,
                        videoStartedAtHostTime: nativeFirstFrameHostTime,
                        to: finalURL
                    )
                    recordingFinalizationLogger.notice("native screen single-pass concatenate+mux finished")
                } catch {
                    try await NativeScreenRecordingFinalizer.concatenate(
                        nativeCompletedSegmentURLs,
                        to: finalURL
                    )
                    warnings.append(String(format: appLocalized("系统声音无损封装失败，视频已保留：%@"), appErrorDescription(error)))
                }
            } else {
                try await NativeScreenRecordingFinalizer.concatenate(
                    nativeCompletedSegmentURLs,
                    to: finalURL
                )
                recordingFinalizationLogger.notice("native screen concatenate finished")
                if nativeAudioResult != nil {
                    warnings.append(appLocalized("系统声音缺少原生视频主时钟，视频已保留"))
                }
            }
            if let nativeAudioResult, nativeAudioResult.droppedSampleCount > 0 {
                warnings.append(String(format: appLocalized("系统声音写入拥塞，丢弃了 %ld 个音频样本块"), nativeAudioResult.droppedSampleCount))
            }
            // A discarded project is moved to Trash and can be restored, so
            // its assembled video/audio must remain complete. Only the final
            // PTS statistics are unused by discard/restart callers.
            if !discarding {
                if let liveFinal = (nativeFrameMonitor as? NativeScreenFrameMonitor)?.finalMeasurement() {
                    lastMeasurement = liveFinal
                } else if let paused = nativePausedMeasurement {
                    var intervals = nativePausedFrameIntervals
                    let diagnostics: FrameIntervalDiagnostics = intervals.isEmpty
                        ? paused.intervalDiagnostics
                        : FrameIntervalDiagnostics(consuming: &intervals)
                    lastMeasurement = FrameRateMeasurement(
                        target: paused.target,
                        receivedFrames: paused.receivedFrames,
                        deliveredFrames: paused.deliveredFrames,
                        idleFrames: paused.idleFrames,
                        elapsed: paused.elapsed,
                        maxFrameInterval: max(paused.maxFrameInterval, diagnostics.maximum),
                        intervalDiagnostics: diagnostics
                    )
                } else {
                    recordingFinalizationLogger.notice("native recording measurement started")
                    lastMeasurement = try await NativeScreenRecordingFinalizer.measurement(
                        at: finalURL,
                        target: requestedFrameRate
                    )
                    recordingFinalizationLogger.notice("native recording measurement finished")
                }
                liveMeasurement = lastMeasurement
            }
            lastStopWarning = warnings.isEmpty ? nil : warnings.joined(separator: appLocalized("；"))
            return finalURL
        }

        guard let captureOutput else { throw ScreenRecorderError.cannotCreateWriter }
        lastMeasurement = try await captureOutput.finish()
        if let captureAudioDiagnostics = await captureOutput.currentAudioDiagnostics() {
            lastSystemAudioDiagnostics = captureAudioDiagnostics
        }
        liveMeasurement = lastMeasurement
        if let nativeAudioResult {
            if let nativeFirstFrameHostTime {
                do {
                    try await RecordingAudioMuxer.muxSystemAudio(
                        nativeAudioResult,
                        videoStartedAtHostTime: nativeFirstFrameHostTime,
                        into: captureOutput.outputURL
                    )
                } catch {
                    warnings.append(String(format: appLocalized("系统声音无损封装失败，视频已保留：%@"), appErrorDescription(error)))
                }
            } else {
                warnings.append(appLocalized("系统声音缺少视频主时钟，视频已保留"))
            }
            if nativeAudioResult.droppedSampleCount > 0 {
                warnings.append(String(format: appLocalized("系统声音写入拥塞，丢弃了 %ld 个音频样本块"), nativeAudioResult.droppedSampleCount))
            }
        }
        let droppedAudioSamples = await captureOutput.droppedAudioSamples()
        if let secondaryStreamTerminalError {
            warnings.append(String(format: appLocalized("所选 App 音频流意外停止，该音轨可能不完整：%@"), appErrorDescription(secondaryStreamTerminalError)))
        }
        if droppedAudioSamples > 0 {
            warnings.append(String(format: appLocalized("系统声音写入拥塞，丢弃了 %ld 个音频样本块"), droppedAudioSamples))
        }
        lastStopWarning = warnings.isEmpty ? nil : warnings.joined(separator: appLocalized("；"))
        return captureOutput.outputURL
    }

    func systemAudioDiagnostics() async -> AudioCaptureDiagnostics? {
        if let nativeSystemAudioOutput,
           let diagnostics = await nativeSystemAudioOutput.currentDiagnostics() {
            return diagnostics
        }
        if let captureOutput,
           let diagnostics = await captureOutput.currentAudioDiagnostics() {
            return diagnostics
        }
        return lastSystemAudioDiagnostics
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // Keep the stopped object alive until its callback is checked. Native
        // resume creates a replacement, so an allocator must not reuse the old
        // address while its identity-only terminal event is still queued.
        let stoppedStream = StoppedCaptureStream(stream)
        Task { @MainActor [weak self, stoppedStream] in
            let streamIdentity = ObjectIdentifier(stoppedStream.stream)
            guard let self,
                  let run = self.runSafety.tokenForDelegate(
                    streamIdentity: streamIdentity
                  ),
                  let role = self.runSafety.role(
                    for: streamIdentity,
                    in: run
                  ) else { return }
            if role == .secondary {
                // 所选 App 音频流意外停止：屏幕画面完好，只记录告警，
                // 不得因此终止整段录制。
                self.secondaryStreamTerminalError = error
                return
            }
            if self.runSafety.lifecycle(for: run) == .starting {
                _ = self.runSafety.deferTerminalDuringStart(error, for: run)
                self.captureOutput?.failStartup(with: error)
            } else if self.runSafety.claimTerminal(error, for: run) {
                self.enterTerminalState(runID: run.runID, error: error)
            }
        }
    }

    func terminalError(for runID: RecordingRunID) -> (any Error)? {
        runSafety.terminalError(for: runID)
    }

    private func handleCaptureOutputTerminal(_ event: CaptureOutputTerminalEvent) {
        if runSafety.lifecycle(for: event.run) == .starting {
            _ = runSafety.deferTerminalDuringStart(event.error, for: event.run)
            return
        }
        guard runSafety.claimTerminal(event.error, for: event.run) else { return }
        enterTerminalState(runID: event.run.runID, error: event.error)
    }

    private func enterTerminalState(runID: RecordingRunID, error: any Error) {
        editorWindowRefresh.stop(for: runID)
        isCapturing = false
        isPaused = false
        measurementTask?.cancel()
        measurementTask = nil
        onUnexpectedStop?(runID, error)
    }

    private func beginPerformanceActivity() {
        guard performanceActivity == nil else { return }
        performanceActivity = ProcessInfo.processInfo.beginActivity(
            options: RecordingPerformanceActivityPolicy.options,
            reason: "正在录制屏幕，需要稳定的帧交付"
        )
    }

    private func endPerformanceActivity() {
        guard let performanceActivity else { return }
        ProcessInfo.processInfo.endActivity(performanceActivity)
        self.performanceActivity = nil
    }

    private func preferredDisplay(
        from displays: [SCDisplay],
        requestedDisplayID: UInt32?
    ) throws -> SCDisplay {
        let resolved = CaptureDisplayResolver.resolve(
            requestedID: requestedDisplayID,
            candidates: displays,
            candidateID: { $0.displayID },
            preferredDefaultID: NSScreen.main.flatMap(
                AppKitCaptureDisplayResolver.displayID(for:)
            )
        )
        guard let resolved else {
            if let requestedDisplayID {
                throw ScreenRecorderError.displayUnavailable(requestedDisplayID)
            }
            throw ScreenRecorderError.noDisplay
        }
        return resolved
    }

}

private struct StoppedCaptureStream: @unchecked Sendable {
    let stream: SCStream

    init(_ stream: SCStream) { self.stream = stream }
}

/// One-shot resumption of the `finish()` continuation, safe to call from the
/// concurrent `finishWriting` completion and the timeout path. The first call
/// wins; later calls (including the 15-second timeout after a normal finish)
/// are ignored, so a wedged encoder can never double-resume the continuation.
final class FinishResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private let continuation: CheckedContinuation<FrameRateMeasurement?, any Error>

    init(_ continuation: CheckedContinuation<FrameRateMeasurement?, any Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<FrameRateMeasurement?, any Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()
        switch result {
        case let .success(measurement):
            continuation.resume(returning: measurement)
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }
}
