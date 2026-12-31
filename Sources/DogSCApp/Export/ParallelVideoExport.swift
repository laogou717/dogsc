import CoreMedia
import Foundation
import os
import RecorderCore
import VideoToolbox

/// Only for a long, uncached interval of an explicit export. The background
/// worker stays single-file and yields to editing and playback as before.
struct ParallelVideoExport {
    let spans: [PreparedVideoSpan]
    private let minimumFrames: Int
    private let minimumSeconds: Double

    init?(duration: Double, rate: OutputFrameRate, cuts: [Double], minimumFrames: Int, minimumSeconds: Double,
          firstFrame: Int = 0) {
        guard minimumFrames > 0, minimumSeconds.isFinite, minimumSeconds > 0,
              firstFrame >= 0, firstFrame < rate.rawValue * 86_400,
              duration >= 2 * minimumSeconds, duration < 86_400,
              let total = try? OutputFrameSchedule(duration: duration, frameRate: rate).frameCount,
              total / 2 >= minimumFrames else { return nil }
        let fps = Double(rate.rawValue)
        let start = Double(firstFrame) / fps
        let middle = total / 2
        // Prefer an existing edit within 2% of the midpoint so that a new
        // independent keyframe falls on a shot change whenever possible.
        func eligible(_ frame: Int) -> Bool {
            let seconds = Double(frame) / fps
            return frame >= minimumFrames && total - frame >= minimumFrames
                && seconds >= minimumSeconds && duration - seconds >= minimumSeconds
        }
        let cut = cuts.lazy.filter { $0 > start && $0 < start + duration }
            .map { Int(($0 * fps).rounded(.up)) - firstFrame }
            .filter { abs($0 - middle) <= total / 50 && eligible($0) }
            .min { abs($0 - middle) < abs($1 - middle) } ?? middle
        guard eligible(cut),
              let left = try? PreparedVideoSpan.covering(first: firstFrame, count: cut,
                                                        end: Double(firstFrame + cut) / fps, rate: rate),
              let right = try? PreparedVideoSpan.covering(first: firstFrame + cut, count: total - cut,
                                                         end: start + duration, rate: rate)
        else { return nil }
        self.minimumFrames = minimumFrames
        self.minimumSeconds = minimumSeconds
        spans = [left, right]
    }

    private init(spans: [PreparedVideoSpan], limits: Self) {
        self.spans = spans
        minimumFrames = limits.minimumFrames
        minimumSeconds = limits.minimumSeconds
    }

    /// Delivery already cuts at reusable GOP boundaries. Balance the two
    /// queues of existing files, rather than introducing another split in
    /// each ten-second file. Skip isolated holes and incomplete pairs.
    func checkpointPairs(_ pending: [PreparedVideoSpan]) -> [Int: Self] {
        var batches = [Int: Self]()
        var frames = [0, 0]
        var seconds = [0.0, 0.0]
        var i = 0
        while i + 1 < pending.count {
            let left = pending[i], right = pending[i + 1]
            guard left.firstFrame + left.frameCount == right.firstFrame else { i += 1; continue }
            let pair = [left, right]
            for lane in pair.indices {
                frames[lane] += pair[lane].frameCount
                seconds[lane] += pair[lane].range.duration
            }
            batches[left.firstFrame] = Self(spans: pair, limits: self)
            i += 2
        }
        guard frames.allSatisfy({ $0 >= minimumFrames }),
              seconds.allSatisfy({ $0 >= minimumSeconds }) else { return [:] }
        return batches
    }

    /// Consult the encoder chosen for the actual output, not the machine
    /// name or the number of CPU cores. Unsupported recommendations opt out.
    static func supported(request: EditorExportRequest, dimensions: CGSize, assemblyWorkspace: UInt64? = nil) async -> Self? {
        let project = request.project
        let duration = request.mediaPlan.outputDuration
        guard duration >= 60, PreparedVideoPlan.canSplit(request),
              !PreparedVideoPlan.requiresContinuousBeauty(project: project, camera: request.mediaPlan.camera),
              await EditorExportPreparation.canUseSecondEncoder else { return nil }
        let size = CanvasDimensions(width: Int(dimensions.width), height: Int(dimensions.height))
        let settings = project.exportSettings
        let codec = settings.resolvedVideoCodec(for: size)
        if let assemblyWorkspace {
            // Paired writers produce exactly the same staged files as the
            // single writer. Recheck their actual budget, including hits.
            guard let free = PreparedVideoDirectory.availableBytes(at: FileManager.default.temporaryDirectory),
                  free >= assemblyWorkspace else { return nil }
        } else {
            let bitrate = ExportEncodingPolicy.videoBitrate(width: size.width, height: size.height,
                frameRate: settings.frameRate.rawValue, codec: codec, quality: settings.quality)
            let bytes = Int64(Double(bitrate) * duration / 8)
            let pcm = PreparedVideoBudget.pcmWorkspace(seconds: duration, matchLoudness: project.audio.matchExportLoudness)
            guard PreparedVideoDirectory.hasSpace(for: bytes * 3 + Int64(pcm)) else { return nil }
        }
        var probe: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(size.width), height: Int32(size.height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &probe)
        guard status == noErr, let probe else { return nil }
        defer { VTCompressionSessionInvalidate(probe) }
        func property(_ key: CFString) -> CFTypeRef? {
            var value: Unmanaged<CFTypeRef>?
            guard VTSessionCopyProperty(probe, key: key, allocator: nil, valueOut: &value) == noErr else { return nil }
            return value?.takeRetainedValue()
        }
        guard let limit = property(kVTCompressionPropertyKey_RecommendedParallelizationLimit) as? NSNumber,
              limit.intValue >= 2,
              let count = property(kVTCompressionPropertyKey_RecommendedParallelizedSubdivisionMinimumFrameCount) as? NSNumber,
              let time = property(kVTCompressionPropertyKey_RecommendedParallelizedSubdivisionMinimumDuration) as? NSDictionary
        else { return nil }
        return Self(duration: duration, rate: settings.frameRate,
                    cuts: request.mediaPlan.primary.slices.map(\.outputStart), minimumFrames: count.intValue,
                    minimumSeconds: CMTimeMakeFromDictionary(time as CFDictionary).seconds)
    }
}

extension ExportRenderInputs {
    func renderParallel(_ plan: ParallelVideoExport, to destination: URL, cursors: Cursors,
                        stage: @escaping @Sendable (ExportStage) -> Void, progress: Progress?) async throws {
        var audio: RenderedExportAudio?
        let files = try await renderParallelParts(plan, cursors: cursors, alongside: {
            audio = try await RenderedExportAudio.prepare(media: media, project: request.project,
                normalizesLoudness: request.normalizesAudioLoudness)
        }, progress: { progress?($0 * 0.95) })
        try await pipeline(to: destination, cursors: cursors, range: nil, audio: audio,
            mode: .assemble(files), stage: stage, progress: { progress?(0.95 + 0.05 * $0) }).run()
    }

    func renderParallelParts(_ plan: ParallelVideoExport, cursors: Cursors, alongside: (() async throws -> Void)?,
                             progress: Progress?,
                             onClosed: (@Sendable (Int, PreparedVideoFile) async -> Void)? = nil) async throws -> [PreparedVideoFile] {
        let directory = try PreparedVideoDirectory()
        let spans = plan.spans
        let total = Double(spans.reduce(0) { $0 + $1.frameCount })
        let completed = OSAllocatedUnfairLock(initialState: spans.map { _ in 0.0 })
        var urls: [URL] = []
        var writers: [DirectExportPipeline] = []
        // Construct readers serially from the immutable graph. Only the two
        // fully isolated pipelines cross task boundaries.
        for (index, span) in spans.enumerated() {
            let url = directory.url.appendingPathComponent("\(index).mp4")
            urls.append(url)
            let writer = try await pipeline(to: url, cursors: cursors, range: span.range,
                audio: nil, mode: .segment(idle: false, parallel: true), progress: { value in
                    completed.withLock { frames in
                        frames[index] = max(frames[index], value * Double(span.frameCount))
                        progress?(frames.reduce(0, +) / total)
                    }
                })
            writers.append(writer)
        }
        async let video = Self.runWriters(writers, spans: spans, urls: urls, directory: directory, onClosed: onClosed)
        try await alongside?()
        let files = try await video
        try Task.checkCancellation()
        try request.assets.validateCurrentVersions()
        return files
    }

    private static func runWriters(_ writers: [DirectExportPipeline], spans: [PreparedVideoSpan], urls: [URL],
                                   directory: PreparedVideoDirectory,
                                   onClosed: (@Sendable (Int, PreparedVideoFile) async -> Void)?) async throws -> [PreparedVideoFile] {
        try await withThrowingTaskGroup(of: (Int, PreparedVideoFile).self) { group in
            for (index, writer) in writers.enumerated() {
                group.addTask {
                    try await writer.run()
                    try Task.checkCancellation()
                    let file = PreparedVideoFile(directory: directory, span: spans[index], url: urls[index])
                    await onClosed?(index, file)
                    return (index, file)
                }
            }
            // Observe errors immediately so a failed encoder cancels its peer.
            var result: [(Int, PreparedVideoFile)] = []
            for try await pair in group { result.append(pair) }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
