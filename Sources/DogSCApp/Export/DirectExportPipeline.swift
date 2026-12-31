import AVFoundation
import CoreImage
import Foundation
import Metal
import OSLog
import RecorderCore
import VideoToolbox

enum ExportVideoCodecPolicy {
    static func codec(width: Int, height: Int, selection: ExportVideoCodec? = nil) -> AVVideoCodecType {
        let chosen = selection ?? ExportSettings().resolvedVideoCodec(
            for: CanvasDimensions(width: width, height: height)
        )
        return chosen == .hevc ? .hevc : .h264
    }
}

/// A cut between two retained timeline segments is not a camera-availability
/// gap. Keep a valid frame across that boundary until the new composition
/// slice can provide its first decoded frame. Clearing the frame at every cut
/// makes the camera layer transparent for ordinary VFR/decode latency.
enum ExportCameraCutContinuity {
    static func frame<Frame>(previous: Frame?, firstFrameInNextSlice: Frame?) -> Frame? {
        firstFrameInNextSlice ?? previous
    }
}

/// One lock owner for cancellation visibility across the task, video queue
/// and audio queue. The pipeline's completion lock protects group membership;
/// it must not double as a cancellation flag on one queue while another queue
/// reads that flag under an unrelated lock.
final class ExportCancellationLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var nextToken: UInt64 = 1
    private var observers: [UInt64: @Sendable () -> Void] = [:]

    var isRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    func addObserver(_ handler: @escaping @Sendable () -> Void) -> UInt64 {
        lock.lock()
        if requested {
            lock.unlock()
            handler()
            return 0
        }
        let token = nextToken
        nextToken &+= 1
        observers[token] = handler
        lock.unlock()
        return token
    }

    func removeObserver(_ token: UInt64) {
        guard token != 0 else { return }
        lock.lock()
        observers.removeValue(forKey: token)
        lock.unlock()
    }

    func request() {
        lock.lock()
        guard !requested else {
            lock.unlock()
            return
        }
        requested = true
        let handlers = Array(observers.values)
        observers.removeAll()
        lock.unlock()
        for handler in handlers { handler() }
    }
}

/// Owns one immutable export job and all serialized AVFoundation writer state.
final class DirectExportPipeline: @unchecked Sendable {
    private static let logger = Logger(subsystem: "cn.laogou.dogsc", category: "export")
    private let videoReader: ExportTimelineVideoReader
    private let recordingSources: [UUID: TimelineRecordingSourceTracks]
    private let insertedSources: [String: LoadedTimelineTrack]
    private let preparedAudio: RenderedExportAudio?
    private let audioReader: ExportSampleReader?
    private let cameraReader: ExportTimelineVideoReader?
    private let motionSession: ExportHTMLMotionSession
    private let ownsMotionSession: Bool
    struct UnverifiedMotion: Error {}
    private let videoDecoder = VideoOverlayDecoder()
    private var videoScope = VideoOverlayDecoder.Scope() // videoQueue only
    private let recordingMatches: [UUID: NormalizedCrop]
    private let aspectTransitions: RecordingAspectTransitions
    private let primaryPlan: TimelineMediaPlan
    private let cameraPlan: TimelineMediaPlan?
    private let writer: AVAssetWriter
    private let deliveryURL: URL?
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    enum VideoMode {
        case render
        /// The selected range is a true edit; only defer the audio mux.
        case picturesOnly
        case segment(idle: Bool, parallel: Bool = false)
        case assemble([PreparedVideoFile])
    }
    private let preparedVideo: PreparedVideoReader?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor?
    // Owned by videoQueue. Accessing the adaptor again for every frame
    // contends with the active compression session's encode lock.
    private var outputPool: CVPixelBufferPool?
    private let canvasSize: CGSize
    private let layoutAspectRatio: Double?
    private let project: RecorderProject
    private let frameRate: OutputFrameRate
    private let outputFrameSchedule: OutputFrameSchedule
    private let renderRange: MediaTimeRange
    private let projectOutputDuration: TimeInterval
    private let sceneWallpaperImages: [String: CIImage]
    private let sceneWallpaperReaders: [String: ExportLoopingWallpaperVideoReader]
    private let wallpaperImage: CIImage?
    private let wallpaperVideoReader: ExportLoopingWallpaperVideoReader?
    private let imageURLs: [String: URL]
    private let cursorSources: [CursorAssetID: CursorRenderSource]
    private let cursorMetricsByAssetID: [CursorAssetID: CursorAssetMetrics]
    private let pointerTrack: ProjectPointerTrack
    private let zoomTrack: ZoomAnimationTrack
    private let screenMotionTrack: ScreenMotionTrack
    private let cameraMotionTrack: CameraMotionTrack
    private let stickerTrack: StickerTransitionTrack
    private let stageHandler: @Sendable (ExportStage) -> Void
    private let progressHandler: (@Sendable (Double) -> Void)?
    private let colorProfile: CoreImageFrameColorProfile
    private let metalCommandQueue: MTLCommandQueue?
    private let context: CIContext
    private struct InFlightExportFrame {
        /// Nil for static-frame reuses whose backing `pixelBuffer` was already
        /// submitted by an earlier FIFO entry in `inFlightFrames` (which is
        /// guaranteed to finish `waitUntilCompleted()` before this entry drains).
        let task: CIRenderTask?
        let pixelBuffer: CVPixelBuffer
        let outputTime: CMTime
        let frameNumber: Int
        let reviewPicture: PlaybackPreparation.Picture?
        /// Retain input IOSurfaces/CVPixelBuffers until the async Metal render
        /// task finishes reading them so the decoder never recycles in-use memory.
        let retainedInputs: [AnyObject]
    }
    private var inFlightFrames: [InFlightExportFrame] = []
    private let maxInFlightFrames = 3
    private let preparationPacer: ExportPreparationPacer?
    private struct ReusableRenderedFrame {
        let sourceBuffer: CVPixelBuffer
        let cameraBuffer: CVPixelBuffer?
        let pictures: PictureInputs
        let normalizedScene: FrameScene
        let pixelBuffer: CVPixelBuffer
    }
    private var lastReusableFrame: ReusableRenderedFrame?

    /// Retain the actual images, not just their addresses. Two times in a GIF
    /// may name the same pixels, while a file replacement at the same path may
    /// change them. A cache eviction can only cause a conservative re-render.
    private struct PictureInputs {
        var inserted: CIImage?
        var stickers: [UUID: CIImage] = [:]

        func matches(_ previous: Self) -> Bool {
            inserted === previous.inserted && stickers.count == previous.stickers.count
                && stickers.allSatisfy { previous.stickers[$0.key] === $0.value }
        }
    }

    private func pictures(for scene: FrameScene) throws -> PictureInputs {
        func frame(_ path: String, _ time: TimeInterval) throws -> CIImage {
            guard let url = imageURLs[path],
                  let image = ImageMediaFrameCache.shared.frame(at: url, time: time) else {
                throw VideoExporterError.unreadableAsset(role: .sticker, path: path, reason: "文件不是可解码的图片。")
            }
            return image
        }
        var inputs = PictureInputs()
        if let image = scene.insertedImage {
            inputs.inserted = try frame(image.sourcePath, image.localTime)
        }
        for sticker in scene.stickers {
            inputs.stickers[sticker.id] = try frame(sticker.relativePath, sticker.sourceTime)
        }
        return inputs
    }

    private struct CachedStaticBackground {
        let key: ExportStaticBackgroundKey
        let buffer: CVPixelBuffer
        let image: CIImage
    }
    private var staticBackgroundLRU: [CachedStaticBackground] = []
    private let maxStaticBackgroundEntries = 4
    private var lastCameraImageBuffer: CVPixelBuffer?
    private var lastCameraImageTransform: CGAffineTransform = .identity
    private var lastCameraImageCrop: NormalizedCrop?
    private var lastCameraImage: CIImage?
    private let group = DispatchGroup()
    private let videoQueue: DispatchQueue
    private let audioQueue: DispatchQueue
    private let finishQueue: DispatchQueue
    private let stateLock = NSLock()
    private let completionLock = NSLock()
    private var pipelineError: (any Error)?
    private var videoFinished = false
    private var audioFinished = false
    private var videoGroupEntered = false
    private var audioGroupEntered = false
    private var workersStarted = false
    private let cancellation = ExportCancellationLatch()
    private var watchdog: ExportActivityWatchdog?
    private var frameIndex = 0
    // The video queue sets this once and drains every submitted frame.
    // Read only after the video group has left, or after run() succeeds.
    private(set) var checkpointFrames: Int?
    private var currentCameraPixelBuffer: CVPixelBuffer?
    private var currentCameraSourceID: UUID?
    private let cameraBeautyTracker = CameraBeautyTracker()
    /// Consecutive transient backpressure failures (append / pixel pool).
    /// Reset on every successful append; a sustained run terminates the job
    /// instead of busy-looping inside readiness callbacks.
    private var transientBackpressureCount = 0

    init(
        media: TimelineCompositionBundle,
        wallpaperImage: CIImage?,
        wallpaperVideo: LoadedVideoAsset?,
        sceneWallpaperImages: [String: CIImage] = [:],
        sceneWallpaperVideos: [String: LoadedVideoAsset] = [:],
        imageURLs: [String: URL] = [:],
        outputURL: URL,
        canvasSize: CGSize,
        project: RecorderProject,
        cursorSources: [CursorAssetID: CursorRenderSource],
        frameRate: OutputFrameRate,
        outputRange: MediaTimeRange? = nil,
        preparedAudio: RenderedExportAudio? = nil,
        mode: VideoMode = .render,
        verifyMotionResources: Bool = false,
        motionCache: PreparedMotionCache? = nil,
        cachedMotionOnly: Bool = false,
        previewSession: ExportHTMLMotionSession? = nil,
        preparationPacer: ExportPreparationPacer? = nil,
        stageHandler: @escaping @Sendable (ExportStage) -> Void = { _ in },
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws {
        let isSegment: Bool
        let idle: Bool
        let clipRange: MediaTimeRange?
        switch mode {
        case let .segment(background, _):
            isSegment = true
            idle = background
            clipRange = nil
        case .picturesOnly:
            isSegment = true
            idle = false
            clipRange = outputRange
        case .render, .assemble:
            isSegment = false
            idle = false
            clipRange = outputRange
        }
        ownsMotionSession = previewSession == nil
        motionSession = previewSession ?? ExportHTMLMotionSession(verifyResources: verifyMotionResources,
            pacer: preparationPacer, cache: motionCache, cachedOnly: cachedMotionOnly)
        self.preparationPacer = preparationPacer
        let qos: DispatchQoS = idle || preparationPacer != nil ? .utility : .userInitiated
        videoQueue = DispatchQueue(label: "cn.laogou.dogsc.export.video",
                                   qos: qos)
        audioQueue = DispatchQueue(label: "cn.laogou.dogsc.export.audio", qos: qos)
        finishQueue = DispatchQueue(label: "cn.laogou.dogsc.export.finish", qos: qos)
        let audioSource = try await preparedAudio?.loadSource()
        let colorProfile: CoreImageFrameColorProfile
        do {
            colorProfile = try CoreImageFrameColorProfile(contract: .sdrDesktop)
        } catch {
            throw VideoExporterError.exportFailed(error.localizedDescription)
        }
        self.colorProfile = colorProfile
        let metalQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
        // A review pass must never fall back to a CPU renderer while the
        // transport is live. The normal exporter can still finish later.
        if preparationPacer?.requiresIdle == false && metalQueue == nil { throw CancellationError() }
        self.metalCommandQueue = metalQueue
        context = metalQueue.map {
            colorProfile.makeMetalContext(commandQueue: $0, cacheIntermediates: false)
        } ?? colorProfile.makeContext(cacheIntermediates: false)
        self.canvasSize = canvasSize
        self.layoutAspectRatio = media.layoutAspectRatio(for: project.canvas)
        self.project = project
        self.frameRate = frameRate
        let renderRange = outputRange ?? MediaTimeRange(
            start: 0,
            duration: media.plan.outputDuration
        )!
        self.renderRange = renderRange
        self.preparedAudio = preparedAudio
        projectOutputDuration = media.plan.outputDuration
        let outputFrameSchedule = try OutputFrameSchedule(
            duration: renderRange.duration,
            frameRate: frameRate
        )
        self.outputFrameSchedule = outputFrameSchedule
        // This CMTime only limits asset reading. Frame count and output PTS
        // remain exclusively owned by OutputFrameSchedule above.
        let readerDuration = CMTime(
            seconds: outputFrameSchedule.duration,
            preferredTimescale: 1_000_000_000
        )
        recordingMatches = media.plan.recordingMatches
        self.aspectTransitions = RecordingAspectTransitions(primary: media.plan.primary,
            sourceAspectRatios: media.recordingSources.compactMapValues { tracks in
                tracks.screen.displaySize.map { Double($0.width / max($0.height, 1)) }
            }, crops: Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0.crop) }),
            frameStyles: Dictionary(uniqueKeysWithValues: project.sources.map {
                ($0.id, $0.screenAppearance?.screenFrame ?? project.canvas.screenFrame)
            }), segmentStyles: project.segmentSceneStyles, segmentCrops: project.segmentCrops)
        // Preserve VFR preroll across internal boundaries. An explicit
        // selection still clips both picture sources on the authored clock.
        self.primaryPlan = clipRange.map { TimelineMediaPlan(clipping: media.plan.primary, to: $0) }
            ?? media.plan.primary
        self.cameraPlan = media.plan.camera.map { plan in
            clipRange.map { TimelineMediaPlan(clipping: plan, to: $0) } ?? plan
        }
        self.recordingSources = media.recordingSources
        self.insertedSources = media.insertedSources
        self.sceneWallpaperImages = sceneWallpaperImages
        self.sceneWallpaperReaders = try sceneWallpaperVideos.mapValues { try ExportLoopingWallpaperVideoReader(source: $0) }
        self.wallpaperImage = wallpaperImage
        wallpaperVideoReader = try wallpaperVideo.map {
            try ExportLoopingWallpaperVideoReader(source: $0)
        }
        self.imageURLs = imageURLs
        self.cursorSources = cursorSources
        cursorMetricsByAssetID = cursorSources.mapValues(\.metrics)
        self.pointerTrack = media.plan.pointer
        self.zoomTrack = ZoomAnimationTrack(project.zoomAnimations, outputDuration: media.plan.outputDuration)
        self.screenMotionTrack = ScreenMotionTrack(project.timeline.screenMotionClips)
        self.cameraMotionTrack = CameraMotionTrack(project.timeline.cameraMotionClips)
        self.stickerTrack = StickerTransitionTrack(project.timeline.stickerClips)
        self.stageHandler = stageHandler
        self.progressHandler = progressHandler
        videoReader = ExportTimelineVideoReader(sources: media.recordingSources.mapValues(\.screen),
            inserted: media.insertedSources, offsets: media.plan.sourceTimeOffsets, role: .screenRecording)
        let cameras = media.recordingSources.compactMapValues(\.camera)
        cameraReader = cameras.isEmpty || media.plan.camera == nil ? nil
            : ExportTimelineVideoReader(sources: cameras, role: .cameraRecording)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        // Relocate the index in large, interruptible blocks once the writer
        // has closed the file. Intermediate picture pieces never need it.
        deliveryURL = isSegment ? nil : outputURL
        writer.shouldOptimizeForNetworkUse = false

        if case let .assemble(files) = mode {
            let reader = try await PreparedVideoReader(files: files, schedule: outputFrameSchedule)
            preparedVideo = reader
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: reader.format)
            adaptor = nil
        } else {
            preparedVideo = nil
            let width = Int(canvasSize.width)
            let height = Int(canvasSize.height)
            let selectedCodec = project.exportSettings.resolvedVideoCodec(
                for: CanvasDimensions(width: width, height: height)
            )
            let bitrate = ExportEncodingPolicy.videoBitrate(
                width: width,
                height: height,
                frameRate: frameRate.rawValue,
                codec: selectedCodec,
                quality: project.exportSettings.quality
            )
            let codec = ExportVideoCodecPolicy.codec(width: width, height: height, selection: selectedCodec)
            let profileLevel: String = codec == .hevc
                ? kVTProfileLevel_HEVC_Main_AutoLevel as String
                : AVVideoProfileLevelH264HighAutoLevel
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: frameRate.rawValue,
                AVVideoMaxKeyFrameIntervalKey: frameRate.rawValue * 2,
                AVVideoProfileLevelKey: profileLevel,
                AVVideoAllowFrameReorderingKey: true,
            ]
            if codec == .hevc, clipRange == nil {
                // Keep B-frames within each independently reusable group.
                // Open HEVC groups can reference the preceding edit.
                compression[kVTCompressionPropertyKey_AllowOpenGOP as String] = false
            }
            let encoderKey: CFString
            if case .segment(_, parallel: true) = mode {
                // Don't turn an unavailable second hardware session into a
                // high-load software encode. The caller can retry with one.
                encoderKey = kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
                // Tell the hardware where this independent GOP sits within
                // the full program. Do not change the requested quality.
                compression[kVTCompressionPropertyKey_SourceFrameCount as String] = outputFrameSchedule.frameCount
                compression[kVTCompressionPropertyKey_MoreFramesBeforeStart as String] = renderRange.start > 0
                compression[kVTCompressionPropertyKey_MoreFramesAfterEnd as String] =
                    media.plan.outputDuration - renderRange.end > 0.5 / Double(frameRate.rawValue)
            } else if preparationPacer?.requiresIdle == false {
                encoderKey = kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
            } else {
                encoderKey = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder
            }
            videoInput = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [
                    AVVideoCodecKey: codec,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: compression,
                    AVVideoColorPropertiesKey: colorProfile.avVideoColorProperties,
                    AVVideoEncoderSpecificationKey: [encoderKey as String: true],
                ]
            )
            // Both delivery codecs consume 8-bit 4:2:0 video. Render the
            // final opaque composite into the encoder's format on Apple GPUs,
            // leaving color-managed compositing itself in linear RGB.
            let planar = metalQueue?.device.supportsFamily(.apple7) == true &&
                width.isMultiple(of: 2) && height.isMultiple(of: 2)
            let format = planar ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
            adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: format,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                ]
            )
        }
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = OutputFrameSchedule.presentationTimescale
        guard writer.canAdd(videoInput) else {
            throw VideoExporterError.exportFailed("无法创建硬件视频编码轨")
        }
        writer.add(videoInput)

        let outputAudioTracks = media.mixedAudioTracks
        if !isSegment && !outputAudioTracks.isEmpty {
            guard let audioSource else {
                throw VideoExporterError.exportFailed("导出混音尚未准备完成")
            }
            let encoded = preparedAudio?.soundtrack != nil
            let input: AVAssetWriterInput
            if encoded {
                // The default movie clock (600 Hz) rounds the cached AAC
                // edit list down on remux. Preserve sample-accurate tails.
                writer.movieTimeScale = 48_000
                // Keep the original AAC packets and both trim attachments.
                // Decoding and re-encoding would introduce a second priming
                // interval and another lossy generation at each title edit.
                let formats = try await audioSource.track.load(.formatDescriptions)
                guard formats.count == 1, let format = formats.first,
                      CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC,
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format),
                      asbd.pointee.mSampleRate == 48_000, asbd.pointee.mChannelsPerFrame == 2,
                      audioSource.timeRange.start == .zero,
                      abs(audioSource.timeRange.duration.seconds - renderRange.duration) <= 0.002
                else { throw VideoExporterError.exportFailed("预处理音轨与当前成片不匹配") }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            } else {
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: ExportEncodingPolicy.audioBitrate,
                ])
            }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            ]
            let reader = try AVAssetReader(asset: audioSource.asset)
            let output = AVAssetReaderTrackOutput(track: audioSource.track, outputSettings: encoded ? nil : settings)
            if !encoded { reader.timeRange = CMTimeRange(start: .zero, duration: readerDuration) }
            guard reader.canAdd(output) else {
                throw VideoExporterError.exportFailed("无法创建混音读取器")
            }
            reader.add(output)
            audioReader = ExportSampleReader(reader: reader, output: output)

            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw VideoExporterError.exportFailed("无法创建 AAC 混音编码轨")
            }
            writer.add(input)
            audioInput = input
        } else {
            audioReader = nil
            audioInput = nil
        }
    }

    func run() async throws {
        try Task.checkCancellation()
        guard writer.startWriting() else {
            throw writer.error ?? VideoExporterError.exportFailed("编码器无法启动")
        }
        writer.startSession(atSourceTime: .zero)
        if let audioReader, !audioReader.startReading() {
            if writer.status == .writing { writer.cancelWriting() }
            throw audioReader.error ?? VideoExporterError.exportFailed("混音素材无法读取")
        }

        watchdog = ExportActivityWatchdog { [weak self] in
            self?.requestStop(error: VideoExporterError.exportFailed(
                "媒体处理已超过 120 秒没有进展，导出已停止。请重试导出。"
            ))
        }
        defer {
            watchdog?.cancel()
            if ownsMotionSession { Task { @MainActor [motionSession] in motionSession.close() } }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                completionLock.lock()
                if cancellation.isRequested {
                    completionLock.unlock()
                    audioReader?.cancelReading()
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume(throwing: currentError() ?? VideoExporterError.cancelled)
                    return
                }
                group.enter()
                videoGroupEntered = true
                if audioInput != nil, audioReader != nil {
                    group.enter()
                    audioGroupEntered = true
                }
                videoInput.requestMediaDataWhenReady(
                    on: videoQueue
                ) { [self] in
                    processVideo()
                }

                if let audioInput, audioReader != nil {
                    audioInput.requestMediaDataWhenReady(
                        on: audioQueue
                    ) { [self] in
                        processAudio()
                    }
                }
                workersStarted = true
                completionLock.unlock()

                group.notify(
                    queue: finishQueue
                ) { [self] in
                    // Check the lease once more before closing the writer.
                    if currentError() == nil, let preparationPacer {
                        _ = preparationPacer.waitForFrame(cancellation)
                    }
                    if let pipelineError = currentError() {
                        audioReader?.cancelReading()
                        if writer.status == .writing { writer.cancelWriting() }
                        continuation.resume(throwing: pipelineError)
                        return
                    }
                    if let audioReader, audioReader.status == .failed {
                        if writer.status == .writing { writer.cancelWriting() }
                        continuation.resume(
                            throwing: audioReader.error
                                ?? VideoExporterError.exportFailed("混音读取失败")
                        )
                        return
                    }
                    watchdog?.recordProgress()
                    guard writer.status == .writing else {
                        continuation.resume(throwing: writer.error
                            ?? VideoExporterError.exportFailed("编码器结束异常"))
                        return
                    }
                    stageHandler(.finishing)
                    // The final encoded frame/audio packet can extend past a
                    // non-frame-aligned selection. End the file at the authored
                    // boundary, rather than at the end of that packet.
                    writer.endSession(atSourceTime: CMTime(
                        seconds: checkpointFrames.map { Double($0) / Double(frameRate.rawValue) }
                            ?? outputFrameSchedule.duration,
                        preferredTimescale: 1_000_000_000
                    ))
                    writer.finishWriting { [self] in
                        if let error = currentError() {
                            continuation.resume(throwing: error)
                        } else if writer.status == .completed {
                            continuation.resume()
                        } else {
                            continuation.resume(
                                throwing: currentError() ?? writer.error
                                    ?? VideoExporterError.exportFailed("编码器结束异常")
                            )
                        }
                    }
                }
            }
        } onCancel: { [self] in
            requestCancellation()
        }
        if let deliveryURL {
            // The writer is closed. A background job can now yield between
            // blocks for as long as the editor is busy.
            watchdog?.cancel()
            do {
                if try await !ExportMovieHeader.placeFirst(in: deliveryURL, pacer: preparationPacer) {
                    Self.logger.notice("Retaining the original MP4 index layout")
                }
            } catch {
                try Task.checkCancellation()
                Self.logger.warning("Could not move the MP4 index. Keeping the completed writer output.")
            }
            try Task.checkCancellation()
        }
    }

    private func copyPreparedVideo(_ reader: PreparedVideoReader) {
        do {
            while !isCancellationRequested, videoInput.isReadyForMoreMediaData {
                if let preparationPacer, !preparationPacer.waitForFrame(cancellation) { break }
                let appended = try autoreleasepool {
                    guard let sample = try reader.next(cancellation: cancellation) else { return false }
                    guard videoInput.append(sample) else {
                        throw writer.error ?? VideoExporterError.exportFailed("无法写入预处理画面")
                    }
                    return true
                }
                if !appended {
                    finishVideo(error: nil)
                    return
                }
                frameIndex += 1
                watchdog?.recordProgress()
                if frameIndex.isMultiple(of: frameRate.rawValue) || frameIndex == outputFrameSchedule.frameCount {
                    progressHandler?(Double(frameIndex) / Double(outputFrameSchedule.frameCount))
                }
            }
            if isCancellationRequested { finishVideo(error: nil) }
        } catch {
            finishVideo(error: error)
        }
    }

    private func processVideo() {
        guard !hasVideoFinished else { return }
        if let preparedVideo { return copyPreparedVideo(preparedVideo) }
        guard let adaptor else { return finishVideo(error: VideoExporterError.cannotCreateSession) }
        let totalFrames = outputFrameSchedule.frameCount
        var submittedAll: Bool { frameIndex >= totalFrames || checkpointFrames != nil }
        guard totalFrames > 0 else {
            finishVideo(error: nil)
            return
        }

        // Overlap Decode (N+1) + Metal GPU Composite (N) + VideoToolbox Encode (N-2)
        // using a 3-frame async CIRenderTask ring so none of the three hardware
        // engines stalls waiting on the others.
        func drainOldestInFlight(transientFailure: inout Bool) -> Bool {
            guard let oldest = inFlightFrames.first else { return true }
            if let task = oldest.task {
                do {
                    _ = try task.waitUntilCompleted()
                } catch {
                    inFlightFrames.removeFirst()
                    finishVideo(error: VideoExporterError.exportFailed("GPU 渲染输出帧失败：\(error.localizedDescription)"))
                    return false
                }
            }
            guard adaptor.append(oldest.pixelBuffer, withPresentationTime: oldest.outputTime) else {
                if writer.status == .failed || writer.error != nil {
                    inFlightFrames.removeFirst()
                    finishVideo(error: writer.error
                        ?? VideoExporterError.exportFailed("写入视频帧失败"))
                } else {
                    // Preserve the already-rendered frame at the front of the
                    // queue so the next readiness callback appends it without
                    // re-decoding or re-rendering.
                    transientFailure = true
                }
                return false
            }
            if let picture = oldest.reviewPicture {
                preparationPacer?.displayReview?.offer(picture)
            }
            inFlightFrames.removeFirst()
            watchdog?.recordProgress()
            transientBackpressureCount = 0
            let completedCount = oldest.frameNumber + 1
            if completedCount == totalFrames
                || completedCount.isMultiple(of: max(frameRate.rawValue / 10, 1)) {
                progressHandler?(Double(completedCount) / Double(totalFrames))
            }
            return true
        }

        while !hasVideoFinished,
              !isCancellationRequested,
              videoInput.isReadyForMoreMediaData,
              (!submittedAll || !inFlightFrames.isEmpty) {
            var transientFailure = false
            autoreleasepool {
                if writer.status == .failed {
                    finishVideo(error: writer.error
                        ?? VideoExporterError.exportFailed("视频编码器已失效"))
                    return
                }

                // If the ring is full or all frames are submitted, retire the
                // oldest completed GPU render into VideoToolbox first.
                let limit = preparationPacer?.inFlightLimit ?? maxInFlightFrames
                if inFlightFrames.count >= limit || submittedAll {
                    _ = drainOldestInFlight(transientFailure: &transientFailure)
                    return
                }

                if let preparationPacer, !preparationPacer.waitForFrame(cancellation,
                    outputTime: renderRange.start + Double(frameIndex) / Double(frameRate.rawValue)) {
                    if preparationPacer.checkpointRequested {
                        if frameIndex == 0 {
                            finishVideo(error: CancellationError())
                        } else {
                            checkpointFrames = frameIndex
                        }
                    }
                    return
                }
                let frame: DecodedFrame
                do {
                    if let next = preparedFrame {
                        frame = next
                    } else {
                        frame = try decodeFrame(at: frameIndex)
                        preparedFrame = frame
                    }
                } catch {
                    finishVideo(error: error)
                    return
                }
                let outputTime = frame.outputTime
                let targetSeconds = frame.targetSeconds
                let sourcePixelBuffer = frame.screenBuffer
                let cameraBuffer = frame.cameraBuffer
                let cameraSlice = frame.cameraSlice
                let renderPlan = frame.plan
                func reviewPicture(_ buffer: CVPixelBuffer) -> PlaybackPreparation.Picture? {
                    guard preparationPacer?.displayReview != nil, frameRate.rawValue >= 60,
                          PlaybackPreparation.canShare(renderPlan.scene) else { return nil }
                    return .init(buffer: buffer, time: targetSeconds, cueID: renderPlan.scene.subtitle?.cueID,
                                 color: renderPlan.scene.color)
                }
                let pictures: PictureInputs
                do {
                    pictures = try self.pictures(for: renderPlan.scene)
                } catch {
                    finishVideo(error: error)
                    return
                }
                // Bit-exact static-frame reuse: when the decoded screen & camera
                // buffers and the time-normalized scene are identical to the
                // previous frame (e.g. VFR pauses or 30fps footage in 60fps
                // export), skip Core Image graph construction and Metal GPU
                // rendering completely and reuse the read-only completed buffer.
                let reusableCandidate: FrameScene?
                if Self.isStaticReusableScene(renderPlan.scene) {
                    var normalized = renderPlan.scene
                    normalized.time = 0
                    // Local clocks have already resolved to images above.
                    // Keep every evaluated pose, effect, opacity and subtitle.
                    if normalized.insertedImage != nil { normalized.insertedImage?.localTime = 0 }
                    for index in normalized.stickers.indices { normalized.stickers[index].sourceTime = 0 }
                    reusableCandidate = normalized
                } else {
                    reusableCandidate = nil
                }
                if let normalizedScene = reusableCandidate,
                   let reusable = lastReusableFrame,
                   (pictures.inserted != nil || sourcePixelBuffer === reusable.sourceBuffer),
                   pictures.matches(reusable.pictures),
                   cameraBuffer === reusable.cameraBuffer,
                   normalizedScene == reusable.normalizedScene {
                    inFlightFrames.append(InFlightExportFrame(
                        task: nil,
                        pixelBuffer: reusable.pixelBuffer,
                        outputTime: outputTime,
                        frameNumber: frameIndex,
                        reviewPicture: reviewPicture(reusable.pixelBuffer),
                        retainedInputs: []
                    ))
                    preparedFrame = nil
                    frameIndex += 1
                    return
                }

                if outputPool == nil { outputPool = adaptor.pixelBufferPool }
                guard let pool = outputPool else {
                    if !inFlightFrames.isEmpty {
                        _ = drainOldestInFlight(transientFailure: &transientFailure)
                    } else {
                        transientFailure = true
                    }
                    return
                }

                var destinationBuffer: CVPixelBuffer?
                let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destinationBuffer)
                guard status == kCVReturnSuccess, let destinationBuffer else {
                    // If in-flight frames are holding pool buffers, drain one to
                    // recycle it before yielding to backpressure.
                    if !inFlightFrames.isEmpty {
                        _ = drainOldestInFlight(transientFailure: &transientFailure)
                    } else {
                        transientFailure = true
                    }
                    return
                }
                let cursorSource = renderPlan.scene.cursor.flatMap {
                    cursorSources[$0.assetID]
                }
                let wallpaperFrame: CIImage?
                var wallpaperBuffer: CVPixelBuffer?
                do {
                    if let key = renderPlan.scene.background.source.sceneResourceKey,
                       sceneWallpaperReaders[key] != nil || sceneWallpaperImages[key] != nil {
                        if let sample = try sceneWallpaperReaders[key]?.frame(
                            at: targetSeconds,
                            cancellation: cancellation,
                            onProgress: { self.watchdog?.recordProgress() }
                        ) {
                            wallpaperFrame = sample.image
                            wallpaperBuffer = sample.buffer
                        } else {
                            wallpaperFrame = sceneWallpaperImages[key]
                        }
                    } else if let sample = try wallpaperVideoReader?.frame(
                        at: targetSeconds,
                        cancellation: cancellation,
                        onProgress: { self.watchdog?.recordProgress() }
                    ) {
                        wallpaperFrame = sample.image
                        wallpaperBuffer = sample.buffer
                    } else {
                        wallpaperFrame = wallpaperImage
                    }
                } catch {
                    finishVideo(error: error)
                    return
                }
                let preparedBackground = preparedStaticBackground(
                    scene: renderPlan.scene.background,
                    canvasSize: renderPlan.scene.canvasSize,
                    wallpaperFrame: wallpaperFrame
                )
                var motionBuffers: [CVPixelBuffer] = []
                var resources = SharedFrameRenderResources(
                    screen: frame.screen, camera: frame.camera, wallpaper: wallpaperFrame,
                    cursor: cursorSource?.image, stickers: [:], animations: [:],
                    preparedBackground: preparedBackground?.image)
                do {
                    resources.videos = try videoImages(for: renderPlan.scene, at: targetSeconds)
                    resources.cameraBeauty = CameraBeautyFrame(tracker: cameraBeautyTracker,
                        time: cameraSlice?.sourceTime(atOutputTime: targetSeconds) ?? targetSeconds,
                        sourceID: cameraSlice?.sourceID)
                    resources.timedStickers = pictures.stickers
                    resources.insertedImage = pictures.inserted
                    // Consume motion pictures in order. Once the raster is
                    // immutable, overlap its upload with the next decode.
                    preparedFrame = nil
                    if let work = frame.motion {
                        defer { work.task.cancel() }
                        if frameIndex + 1 < totalFrames, !isCancellationRequested {
                            try work.captured.wait(cancellation: cancellation, timeout: 30,
                                timeoutError: renderTimeout(at: targetSeconds))
                            preparedFrame = try decodeFrame(at: frameIndex + 1)
                        }
                        let images = try work.result.wait(cancellation: cancellation, timeout: 30,
                            timeoutError: renderTimeout(at: targetSeconds))
                        resources.animations = images.overlays
                        resources.insertedMotion = images.inserted
                        resources.opaqueAnimations = images.opaque
                        motionBuffers = images.buffers
                    }
                } catch {
                    finishVideo(error: error)
                    return
                }
                let canvasRect = CGRect(origin: .zero, size: canvasSize)
                guard let outputImage = SharedFrameCompositor.composite(
                    renderPlan,
                    resources: resources,
                    extent: canvasRect
                ) else {
                    finishVideo(error: VideoExporterError.exportFailed("无法合成输出帧"))
                    return
                }
                colorProfile.applyAttachments(to: destinationBuffer)
                let destination = CIRenderDestination(pixelBuffer: destinationBuffer)
                destination.colorSpace = colorProfile.outputColorSpace
                do {
                    let renderTask = try context.startTask(
                        toRender: outputImage,
                        from: canvasRect,
                        to: destination,
                        at: .zero
                    )
                    var retained: [AnyObject] = [sourcePixelBuffer]
                    // An overlay's CIImage owns the decoder's backing surface.
                    // Its reader can recycle that surface as soon as it advances,
                    // especially while the first GPU submission is still compiling.
                    for image in resources.videos.values { retained.append(image) }
                    // Never recycle a motion IOSurface while the GPU can still read it.
                    for buffer in motionBuffers { retained.append(buffer) }
                    if let cameraBuffer { retained.append(cameraBuffer) }
                    if let wallpaperBuffer { retained.append(wallpaperBuffer) }
                    if let bg = preparedBackground?.buffer { retained.append(bg) }
                    inFlightFrames.append(InFlightExportFrame(
                        task: renderTask,
                        pixelBuffer: destinationBuffer,
                        outputTime: outputTime,
                        frameNumber: frameIndex,
                        reviewPicture: reviewPicture(destinationBuffer),
                        retainedInputs: retained
                    ))
                    if let normalizedScene = reusableCandidate {
                        lastReusableFrame = ReusableRenderedFrame(
                            sourceBuffer: sourcePixelBuffer,
                            cameraBuffer: cameraBuffer,
                            pictures: pictures,
                            normalizedScene: normalizedScene,
                            pixelBuffer: destinationBuffer
                        )
                    } else {
                        lastReusableFrame = nil
                    }
                    frameIndex += 1
                } catch {
                    finishVideo(error: VideoExporterError.exportFailed("提交 GPU 渲染失败：\(error.localizedDescription)"))
                    return
                }
            }
            guard !transientFailure else {
                transientBackpressureCount += 1
                guard transientBackpressureCount < 32 else {
                    finishVideo(error: VideoExporterError.exportFailed("编码器持续未就绪，导出中止"))
                    return
                }
                return
            }
        }

        if (submittedAll && inFlightFrames.isEmpty) || isCancellationRequested {
            finishVideo(error: nil)
        }
    }

    private var isCancellationRequested: Bool {
        cancellation.isRequested
    }

    private func videoImages(for scene: FrameScene, at outputTime: Double) throws -> [UUID: CIImage] {
        let changed = videoScope.update(Set(scene.videos.map(\.id)))
        guard !scene.videos.isEmpty else {
            if changed { Task { [videoDecoder, videoScope] in await videoDecoder.apply(videoScope) } }
            return [:]
        }
        let pending = ExportPendingResult<[UUID: CIImage]>()
        let task = Task { [videoDecoder, videoScope] in
            var images: [UUID: CIImage] = [:]
            for video in scene.videos {
                if Task.isCancelled {
                    pending.complete(.failure(VideoExporterError.cancelled))
                    return
                }
                guard let image = await videoDecoder.frame(clip: video.id, path: video.sourcePath, at: video.sourceTime, scope: videoScope) else {
                    let message = String(format: appLocalized("无法读取叠加视频「%@」的画面（成片 %.3f 秒）。"),
                        URL(fileURLWithPath: video.sourcePath).lastPathComponent, outputTime)
                    pending.complete(.failure(VideoExporterError.exportFailed(message)))
                    return
                }
                images[video.id] = image
            }
            pending.complete(.success(images))
        }
        defer { task.cancel() }
        return try pending.wait(cancellation: cancellation, timeout: 30,
            timeoutError: renderTimeout(at: outputTime))
    }

    // videoQueue owns this slot. It survives a writer/pool retry, so the
    // reader and HTML page never have to seek backwards to retry an append.
    private var preparedFrame: DecodedFrame?

    private struct DecodedFrame {
        let outputTime: CMTime
        let targetSeconds: Double
        let screenBuffer: CVPixelBuffer
        let cameraBuffer: CVPixelBuffer?
        let cameraSlice: TimelineMediaSlice?
        let screen: CIImage
        let camera: CIImage?
        let plan: FrameRenderPlan
        let motion: MotionWork?
    }

    private func decodeFrame(at frameIndex: Int) throws -> DecodedFrame {
        guard let outputFrame = outputFrameSchedule.frame(at: frameIndex) else {
            throw VideoExporterError.exportFailed("输出帧时间表越界")
        }
        let outputTime = CMTime(
            value: outputFrame.presentationTimeValue,
            timescale: outputFrame.presentationTimescale
        )
        // Add exact tick offsets before converting to seconds. Adding two
        // rounded seconds (e.g. 0.15 + 0.95) can put the first frame of a
        // 1.1 s overlay on the wrong side of its start. Never round an
        // off-grid selection or change the writer's zero-based PTS.
        let scale = Double(outputFrame.presentationTimescale)
        let start = renderRange.start
        let startTick = (start * scale).rounded()
        let timelineTime = startTick / scale == start
            ? (startTick + Double(outputFrame.presentationTimeValue)) / scale
            : start + outputTime.seconds
        let targetSeconds = min(timelineTime, renderRange.end - min(0.000_000_01, renderRange.duration / 2))
        guard let slice = primaryPlan.slice(atOutputTime: targetSeconds) else {
            throw VideoExporterError.exportFailed("成片时间没有对应的主录屏片段")
        }

        let cameraSlice = cameraPlan?.slice(atOutputTime: targetSeconds)
        let cameraBuffer: CVPixelBuffer?
        guard let sourcePixelBuffer = try videoReader.frame(in: slice, at: targetSeconds,
            cancellation: cancellation, progress: { watchdog?.recordProgress() }) else {
            throw VideoExporterError.exportFailed("没有读到可渲染的视频帧")
        }
        if let tracks = recordingSources[slice.sourceID], tracks.usesCameraAsPrimary,
           slice.sharesCameraFrame(with: cameraSlice,
                                   at: targetSeconds, sourceOffset: tracks.screen.timeRange.start.seconds) {
            cameraBuffer = sourcePixelBuffer
        } else {
            cameraBuffer = try cameraPixelBuffer(at: targetSeconds, slice: cameraSlice)
        }
        let sourceImage = VideoExporter.orientVideoFrameForDisplay(
            CIImage(cvPixelBuffer: sourcePixelBuffer),
            preferredTransform: slice.media.flatMap { insertedSources[$0.path]?.preferredTransform }
                ?? recordingSources[slice.sourceID]?.screen.preferredTransform ?? .identity
        )
        let cameraImage: CIImage? = cameraBuffer.map { pixelBuffer in
            let preferredTransform = cameraSlice
                .flatMap { recordingSources[$0.sourceID]?.camera?.preferredTransform } ?? .identity
            let cameraContentCrop = cameraSlice
                .flatMap { recordingSources[$0.sourceID]?.cameraContentCrop }
            // Reuse the exact `CIImage` wrapper when the camera decoder
            // repeats the same CVPixelBuffer (e.g. 30fps camera in 60fps
            // export) so `CameraBeautyTracker` skips redundant Vision passes.
            if let cached = lastCameraImage,
               lastCameraImageBuffer === pixelBuffer,
               lastCameraImageTransform == preferredTransform,
               lastCameraImageCrop == cameraContentCrop {
                return cached
            }
            let oriented = VideoExporter.orientVideoFrameForDisplay(
                CIImage(cvPixelBuffer: pixelBuffer),
                preferredTransform: preferredTransform
            )
            let finalImage = cameraContentCrop.map {
                CameraLetterboxAnalysis.cropped(oriented, to: $0)
            } ?? oriented
            lastCameraImageBuffer = pixelBuffer
            lastCameraImageTransform = preferredTransform
            lastCameraImageCrop = cameraContentCrop
            lastCameraImage = finalImage
            return finalImage
        }
        let renderPlan = FrameSceneEvaluator.renderPlan(
            project: project,
            presentationTime: targetSeconds,
            outputDuration: projectOutputDuration,
            frameRate: frameRate.rawValue,
            canvasSize: CompositionSize(
                width: canvasSize.width,
                height: canvasSize.height
            ),
            sourceAspectRatio: sourceImage.extent.width
                / max(sourceImage.extent.height, 1),
            cameraSourceSize: cameraImage.map {
                CompositionSize(width: $0.extent.width, height: $0.extent.height)
            },
            pointerTrack: pointerTrack,
            cursorMetrics: cursorSources[project.cursorStyle.assetID]?.metrics,
            cursorMetricsByAssetID: cursorMetricsByAssetID,
            zoomTrack: zoomTrack,
            screenMotionTrack: screenMotionTrack,
            cameraMotionTrack: cameraMotionTrack,
            stickerTrack: stickerTrack,
            cameraTimeline: cameraPlan,
            recordingSourceID: slice.media == nil ? slice.sourceID : nil,
            recordingMatches: recordingMatches,
            recordingAspects: aspectTransitions,
            layoutAspectRatio: layoutAspectRatio
        )

        return DecodedFrame(outputTime: outputTime, targetSeconds: targetSeconds,
            screenBuffer: sourcePixelBuffer, cameraBuffer: cameraBuffer, cameraSlice: cameraSlice,
            screen: sourceImage, camera: cameraImage, plan: renderPlan,
            motion: startMotion(for: renderPlan.scene, frame: frameIndex,
                                time: targetSeconds, slice: slice))
    }

    private struct MotionImages {
        var overlays: [UUID: CIImage] = [:]
        var inserted: CIImage?
        var opaque: Set<UUID> = []
        var buffers: [CVPixelBuffer] = []
    }

    private struct MotionWork {
        let captured: ExportPendingResult<Void>
        let result: ExportPendingResult<MotionImages>
        let task: Task<Void, Never>
    }

    private func startMotion(for scene: FrameScene, frame: Int, time: Double, slice: TimelineMediaSlice) -> MotionWork? {
        guard !scene.animations.isEmpty || scene.insertedMotion != nil else { return nil }
        let captured = ExportPendingResult<Void>()
        let pending = ExportPendingResult<MotionImages>()
        let fps = Double(max(frameRate.rawValue, 1))
        let canvas = canvasSize
        let pages = scene.animations.filter { HTMLMotion.isHTMLMotion($0.sourcePath) }
        // Sample every layer on its own clock. Reserve the lookahead pool
        // for at most one layer, even when many clips enter on the same tick.
        let remaining = outputFrameSchedule.frameCount - frame
        let runs = pages.enumerated().map { index, page -> TimelineMotionQueue.Run? in
            // A manual preview already has a lookahead queue for its main
            // track. Its overlays still benefit from exact regional paints.
            let primary = ownsMotionSession && index == 0 && scene.insertedMotion == nil
            let end = primary ? project.timeline.animationClips.first { $0.id == page.id }?.timing.endTime : nil
            return .init(localTime: page.localTime, rate: frameRate.rawValue, playbackRate: page.playbackRate,
                         remaining: end.map { $0 - time } ?? 1 / fps, count: remaining,
                         isPrimary: primary, layerID: page.id)
        }
        let insertedRun: TimelineMotionQueue.Run? = ownsMotionSession ? scene.insertedMotion.flatMap {
            .init(localTime: $0.localTime, rate: frameRate.rawValue, playbackRate: $0.playbackRate,
                  remaining: slice.outputEnd - time, count: remaining, layerID: slice.segmentID)
        } : nil
        let task = Task { @MainActor [motionSession] in
            var released = false
            func releasePage() {
                released = true
                captured.complete(.success(()))
            }
            // Errors before the last snapshot must wake the consumer too.
            defer { if !released { captured.complete(.success(())) } }
            var images = MotionImages()
            for (index, animation) in pages.enumerated() {
                if Task.isCancelled {
                    pending.complete(.failure(VideoExporterError.cancelled))
                    return
                }
                let width = max(canvas.width * CGFloat(animation.width), 2)
                let size = CGSize(width: width, height: max(width * canvas.height / max(canvas.width, 1), 2))
                let time = (animation.localTime * fps + 1e-6).rounded(.down) / fps
                guard let layer = await motionSession.layer(path: ProjectFiles.resolve(animation.sourcePath),
                    properties: animation.properties, time: time, pixelSize: size, edits: animation.elementEdits,
                    checkOpacity: animation.opacity == 1 && animation.width >= 1 && !animation.hostsCamera
                        && animation.movingMatte == nil, run: runs[index], didCapture: {
                            if index == pages.count - 1 && scene.insertedMotion == nil { releasePage() }
                        }) else {
                    pending.complete(.failure(motionSession.verifyResources ? UnverifiedMotion() : Self.motionRenderFailure(animation.sourcePath)))
                    return
                }
                images.overlays[animation.id] = layer.image
                if layer.opaque { images.opaque.insert(animation.id) }
                if let buffer = layer.buffer { images.buffers.append(buffer) }
            }
            if let motion = scene.insertedMotion {
                let time = (motion.localTime * fps + 1e-6).rounded(.down) / fps
                guard let layer = await motionSession.layer(path: ProjectFiles.resolve(motion.sourcePath),
                    properties: motion.properties, time: time, pixelSize: HTMLMotion.insertedPixelSize(scene),
                    edits: motion.elementEdits, checkOpacity: false, mainTrack: true, run: insertedRun, didCapture: releasePage) else {
                    pending.complete(.failure(motionSession.verifyResources ? UnverifiedMotion() : Self.motionRenderFailure(motion.sourcePath)))
                    return
                }
                images.inserted = layer.image
                if let buffer = layer.buffer { images.buffers.append(buffer) }
            }
            pending.complete(.success(images))
        }
        return MotionWork(captured: captured, result: pending, task: task)
    }

    private func renderTimeout(at time: Double) -> VideoExporterError {
        .exportFailed(String(format: appLocalized("画面渲染超时（成片 %.2f 秒），导出已停止。"), time))
    }

    private static func motionRenderFailure(_ path: String) -> VideoExporterError {
        .exportFailed(String(format: appLocalized("无法渲染动效：%@"), URL(fileURLWithPath: path).lastPathComponent))
    }

    private func cameraPixelBuffer(at time: TimeInterval, slice: TimelineMediaSlice?) throws -> CVPixelBuffer? {
        // A source whose camera is hidden across every one of its segments is
        // never loaded, yet the plan still carries that source's camera slices.
        // Read it as "no camera here" instead of failing the whole export.
        guard let cameraReader, let slice,
              recordingSources[slice.sourceID]?.camera != nil else {
            self.cameraReader?.close()
            currentCameraPixelBuffer = nil
            currentCameraSourceID = nil
            return nil
        }
        let previous = currentCameraSourceID == slice.sourceID ? currentCameraPixelBuffer : nil
        currentCameraSourceID = slice.sourceID
        let frame = try cameraReader.frame(in: slice, at: time, cancellation: cancellation,
            progress: { watchdog?.recordProgress() })
        currentCameraPixelBuffer = ExportCameraCutContinuity.frame(previous: previous, firstFrameInNextSlice: frame)
        return currentCameraPixelBuffer
    }

    private func processAudio() {
        guard !hasAudioFinished, let audioInput, let audioReader else { return }
        while !hasAudioFinished,
              !isCancellationRequested,
              audioInput.isReadyForMoreMediaData {
            if let preparationPacer, !preparationPacer.waitForFrame(cancellation) { break }
            let sample: CMSampleBuffer
            do {
                guard let next = try audioReader.next(cancellation: cancellation,
                    timeoutError: VideoExporterError.exportFailed("混音读取超时，导出已停止。")) else {
                    if let soundtrack = preparedAudio?.soundtrack,
                       audioReader.status != .completed || !soundtrack.isIntact {
                        finishAudio(error: audioReader.error ?? VideoExporterError.exportFailed("预处理音轨读取未完成"))
                        return
                    }
                    finishAudio(error: audioReader.error)
                    return
                }
                sample = next
            } catch {
                finishAudio(error: error)
                return
            }
            watchdog?.recordProgress()
            guard audioInput.append(sample) else {
                finishAudio(error: writer.error ?? VideoExporterError.exportFailed("写入音频失败"))
                return
            }
        }
        if isCancellationRequested {
            finishAudio(error: nil)
        }
    }

    private func finishVideo(error: (any Error)?) {
        completionLock.lock()
        guard !videoFinished else {
            completionLock.unlock()
            return
        }
        videoFinished = true
        let shouldLeave = videoGroupEntered
        completionLock.unlock()
        preparedFrame?.motion?.task.cancel()
        preparedFrame = nil
        if let error { requestStop(error: error) }
        // Wait for any in-flight GPU render tasks before closing readers or
        // releasing input IOSurfaces so Metal never samples torn-down buffers.
        for pending in inFlightFrames {
            if let task = pending.task {
                _ = try? task.waitUntilCompleted()
            }
        }
        inFlightFrames.removeAll(keepingCapacity: false)
        lastReusableFrame = nil
        staticBackgroundLRU.removeAll(keepingCapacity: false)
        lastCameraImageBuffer = nil
        lastCameraImage = nil
        videoReader.close()
        cameraReader?.close()
        wallpaperVideoReader?.close()
        for reader in sceneWallpaperReaders.values { reader.close() }
        preparedVideo?.close()
        videoInput.markAsFinished()
        if shouldLeave { group.leave() }
    }

    private func finishAudio(error: (any Error)?) {
        completionLock.lock()
        guard !audioFinished else {
            completionLock.unlock()
            return
        }
        audioFinished = true
        let shouldLeave = audioGroupEntered
        completionLock.unlock()
        if let error { requestStop(error: error) }
        audioReader?.cancelReading()
        audioInput?.markAsFinished()
        if shouldLeave { group.leave() }
    }

    private var hasVideoFinished: Bool {
        completionLock.lock()
        defer { completionLock.unlock() }
        return videoFinished
    }

    private var hasAudioFinished: Bool {
        completionLock.lock()
        defer { completionLock.unlock() }
        return audioFinished
    }

    private func requestCancellation() {
        requestStop(error: VideoExporterError.cancelled)
    }

    /// Publish the cause before waking either worker. A failure on one input
    /// must also release the other input; otherwise the completion group can
    /// wait forever for a writer that will never become ready again.
    private func requestStop(error: any Error) {
        completionLock.lock()
        guard !cancellation.isRequested else {
            completionLock.unlock()
            return
        }
        setError(error)
        cancellation.request()
        let shouldFinish = workersStarted
        completionLock.unlock()
        if (error as? VideoExporterError) != .cancelled, !(error is CancellationError) {
            Self.logger.error("export stopped: \(error.localizedDescription, privacy: .public)")
        }
        guard shouldFinish else { return }
        // Workers stop waiting through the latch. Readers are then closed on
        // their own serial queues, after any in-flight sample copy has returned.
        videoQueue.async { [self] in finishVideo(error: nil) }
        if audioInput != nil {
            audioQueue.async { [self] in finishAudio(error: nil) }
        }
    }

    private static func isStaticReusableScene(_ scene: FrameScene) -> Bool {
        if case .dynamicFlow = scene.background.source { return false }
        if scene.background.source.isVideo { return false }
        if scene.camera?.beauty.isEnabled == true { return false }
        return scene.animations.isEmpty
            && scene.videos.isEmpty
            && scene.insertedMotion == nil
    }

    private struct ExportStaticBackgroundKey: Equatable {
        let scene: FrameBackgroundScene
        let canvasSize: CompositionSize
        let wallpaperID: ObjectIdentifier?
    }

    /// Renders time-invariant solid/gradient/image/blurred backgrounds once into
    /// a Metal-compatible IOSurface CVPixelBuffer so multi-thousand-frame exports
    /// avoid re-uploading 5K wallpapers and re-running full-canvas Gaussian blurs
    /// on every frame while keeping `cacheIntermediates: false`.
    private func preparedStaticBackground(
        scene: FrameBackgroundScene,
        canvasSize: CompositionSize,
        wallpaperFrame: CIImage?
    ) -> (image: CIImage, buffer: CVPixelBuffer)? {
        if case .dynamicFlow = scene.source {
            return nil
        }
        if scene.source.isVideo {
            return nil
        }
        let key = ExportStaticBackgroundKey(
            scene: scene,
            canvasSize: canvasSize,
            wallpaperID: wallpaperFrame.map(ObjectIdentifier.init)
        )
        if let idx = staticBackgroundLRU.firstIndex(where: { $0.key == key }) {
            let entry = staticBackgroundLRU.remove(at: idx)
            staticBackgroundLRU.append(entry)
            return (entry.image, entry.buffer)
        }
        let width = max(Int(canvasSize.width.rounded()), 2)
        let height = max(Int(canvasSize.height.rounded()), 2)
        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)
        let rendered = SharedFrameRenderer.backgroundImage(
            scene: scene,
            canvasRect: canvasRect,
            wallpaperSource: wallpaperFrame
        )
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let pixelBuffer else {
            return nil
        }
        colorProfile.applyAttachments(to: pixelBuffer)
        context.render(
            rendered,
            to: pixelBuffer,
            bounds: canvasRect,
            colorSpace: colorProfile.outputColorSpace
        )
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        if staticBackgroundLRU.count >= maxStaticBackgroundEntries {
            staticBackgroundLRU.removeFirst()
        }
        staticBackgroundLRU.append(CachedStaticBackground(key: key, buffer: pixelBuffer, image: image))
        return (image, pixelBuffer)
    }

    private func setError(_ error: any Error) {
        stateLock.lock()
        if pipelineError == nil { pipelineError = error }
        stateLock.unlock()
    }

    private func currentError() -> (any Error)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pipelineError
    }
}
