import CoreMedia
import Foundation
import os
import RecorderCore
import VideoToolbox

/// Only for a long, uncached interval of an explicit export. The background
/// worker stays single-file and yields to editing and playback as before.
struct ParallelVideoExport {
    let spans: [PreparedVideoSpan]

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
        spans = [left, right]
    }

    /// Consult the encoder chosen for the actual output, not the machine
    /// name or the number of CPU cores. Unsupported recommendations opt out.
    static func supported(request: EditorExportRequest, dimensions: CGSize, span: PreparedVideoSpan? = nil) async -> Self? {
        let project = request.project
        let duration = span?.range.duration ?? request.mediaPlan.outputDuration
        guard duration >= 60, PreparedVideoPlan.canSplit(request),
              await EditorExportPreparation.canUseSecondEncoder else { return nil }
        let size = CanvasDimensions(width: Int(dimensions.width), height: Int(dimensions.height))
        let settings = project.exportSettings
        let codec = settings.resolvedVideoCodec(for: size)
        let bitrate = ExportEncodingPolicy.videoBitrate(width: size.width, height: size.height,
            frameRate: settings.frameRate.rawValue, codec: codec, quality: settings.quality)
        // Both streams, the delivered movie and fast-start scratch space.
        let length = request.mediaPlan.outputDuration
        let bytes = Int64(Double(bitrate) * length / 8)
        let pcm = PreparedVideoBudget.pcmWorkspace(seconds: length, matchLoudness: request.project.audio.matchExportLoudness)
        guard PreparedVideoDirectory.hasSpace(for: bytes * 3 + Int64(pcm)) else { return nil }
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
                    minimumSeconds: CMTimeMakeFromDictionary(time as CFDictionary).seconds,
                    firstFrame: span?.firstFrame ?? 0)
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
                             progress: Progress?) async throws -> [PreparedVideoFile] {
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
        async let video: Void = Self.runWriters(writers)
        try await alongside?()
        try await video
        try Task.checkCancellation()
        try request.assets.validateCurrentVersions()
        return zip(spans, urls).map { PreparedVideoFile(directory: directory, span: $0, url: $1) }
    }

    private static func runWriters(_ writers: [DirectExportPipeline]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for writer in writers { group.addTask { try await writer.run() } }
            // Observe errors immediately so a failed encoder cancels its peer.
            for try await _ in group {}
        }
    }
}
