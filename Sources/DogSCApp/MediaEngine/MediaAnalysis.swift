import AVFoundation
import CoreMedia
import Foundation
import RecorderCore

struct MediaAssetInventory: Equatable, Sendable {
    var videoTimeRange: MediaTimeRange?
    var audioTimeRange: MediaTimeRange?
    var videoFrameRate: Double? = nil

    var hasVideo: Bool { videoTimeRange != nil }
    var hasAudio: Bool { audioTimeRange != nil }

    static let empty = MediaAssetInventory(
        videoTimeRange: nil,
        audioTimeRange: nil
    )
}

enum MediaAnalysisError: Error, LocalizedError {
    case missingAudioTrack
    case cannotReadAudio
    case unsupportedAudioFormat
    case invalidAudioTimeRange
    case readerFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAudioTrack:
            return appLocalized("媒体中没有可用的音频轨。")
        case .cannotReadAudio:
            return appLocalized("无法创建音频读取器。")
        case .unsupportedAudioFormat:
            return appLocalized("音频轨格式无法用于波形分析。")
        case .invalidAudioTimeRange:
            return appLocalized("音频轨的时间范围为空或无效。")
        case let .readerFailed(message):
            return String(format: appLocalized("音频分析失败：%@"), appLocalized(message))
        }
    }
}

struct TimestampedWaveformAccumulator: Equatable, Sendable {
    let timeRange: MediaTimeRange
    private(set) var peaks: [Double]

    init(timeRange: MediaTimeRange, sampleCount: Int) {
        self.timeRange = timeRange
        peaks = Array(repeating: 0, count: max(sampleCount, 1))
    }


    /// Records one interleaved PCM buffer by contiguous waveform buckets.
    ///
    /// The previous implementation converted every decoded frame back into a
    /// presentation timestamp and then divided by the full track duration to
    /// rediscover its bucket. A several-minute 48 kHz recording performs tens
    /// of millions of those identical mappings. Bucket boundaries are linear,
    /// so derive the frame interval for each touched bucket once and scan the
    /// underlying Int16 samples directly. The maximum over every channel and
    /// frame is mathematically identical to taking a per-frame channel maximum
    /// and then a bucket maximum.
    mutating func record(
        interleavedPCM pcm: UnsafeBufferPointer<Int16>,
        channels: Int,
        sampleRate: Double,
        startingAt presentationTime: TimeInterval
    ) throws {
        guard channels > 0,
              sampleRate.isFinite,
              sampleRate > 0,
              presentationTime.isFinite,
              !pcm.isEmpty else { return }
        let frameCount = pcm.count / channels
        guard frameCount > 0 else { return }

        let bufferEnd = presentationTime + Double(frameCount) / sampleRate
        let clippedStart = max(presentationTime, timeRange.start)
        let clippedEnd = min(bufferEnd, timeRange.end)
        guard clippedStart < clippedEnd else { return }

        let bucketCount = peaks.count
        let bucketDuration = timeRange.duration / Double(bucketCount)
        guard bucketDuration.isFinite, bucketDuration > 0 else { return }

        let firstBucket = min(max(
            Int(floor((clippedStart - timeRange.start) / bucketDuration)),
            0
        ), bucketCount - 1)
        // Use half a source frame to keep the end-exclusive boundary inside
        // the final touched bucket without relying on a fixed time epsilon.
        let finalIncludedTime = max(
            clippedStart,
            clippedEnd - 0.5 / sampleRate
        )
        let lastBucket = min(max(
            Int(floor((finalIncludedTime - timeRange.start) / bucketDuration)),
            0
        ), bucketCount - 1)
        guard firstBucket <= lastBucket else { return }

        for bucket in firstBucket...lastBucket {
            if bucket & 63 == 0 { try Task.checkCancellation() }
            let bucketStart = timeRange.start + Double(bucket) * bucketDuration
            let bucketEnd = bucketStart + bucketDuration
            let startFrame = waveformFrameBoundary(
                at: bucketStart,
                relativeTo: presentationTime,
                sampleRate: sampleRate,
                frameCount: frameCount
            )
            let endFrame = waveformFrameBoundary(
                at: bucketEnd,
                relativeTo: presentationTime,
                sampleRate: sampleRate,
                frameCount: frameCount
            )
            guard startFrame < endFrame else { continue }

            let sampleStart = startFrame * channels
            let sampleEnd = min(endFrame * channels, pcm.count)
            guard let baseAddress = pcm.baseAddress else { continue }
            var magnitude: Int32 = 0
            var cursor = baseAddress.advanced(by: sampleStart)
            let end = baseAddress.advanced(by: sampleEnd)
            while cursor < end {
                let value = Int32(cursor.pointee)
                magnitude = max(magnitude, value >= 0 ? value : -value)
                cursor = cursor.advanced(by: 1)
            }
            peaks[bucket] = max(peaks[bucket], Double(magnitude) / 32_768.0)
        }
    }

    private func waveformFrameBoundary(
        at time: TimeInterval,
        relativeTo presentationTime: TimeInterval,
        sampleRate: Double,
        frameCount: Int
    ) -> Int {
        // Subtract a tiny scale-relative tolerance so an exact PCM boundary
        // represented as 4799.999999999 or 4800.000000001 maps identically.
        let rawFrame = (time - presentationTime) * sampleRate
        let tolerance = max(abs(rawFrame), 1) * Double.ulpOfOne * 16
        return min(max(Int(ceil(rawFrame - tolerance)), 0), frameCount)
    }

    // Close-miked speech and soft USB input can sit below the noise gate
    // used for programme sound. The live and saved voiceover share one
    // fixed, perceptual display scale. This never affects the audio gain.
    static func narrationAmplitude(_ peak: Double) -> Double {
        min(1, sqrt(max(0, peak)) * 1.35)
    }

    var normalizedSamples: [Double] {
        peaks.map { rawPeak in
            let noiseFloor = 0.012
            guard rawPeak > noiseFloor else { return 0 }
            let elevated = (rawPeak - noiseFloor) / (1.0 - noiseFloor)
            let curved = pow(elevated, 0.95)
            return min(max(curved, 0), 1)
        }
    }
}

/// Read-only media inspection used by the editor. Timeline availability is
/// derived from the files that actually exist, never from the recorder setup
/// toggles that happened to be active when the project was created.
enum MediaAnalyzer {
    /// Immutable metadata handed to one decoder worker. No reader is shared
    /// with the task that loaded the track.
    private struct WaveformSource: @unchecked Sendable {
        let asset: AVAsset
        let track: AVAssetTrack
    }

    /// Produces normalized peak samples from the actual PCM stream. Silence is
    /// represented as zero; the UI must not manufacture a minimum green bar.
    static func waveform(_ url: URL?, sampleCount: Int = 160) async throws -> [Double] {
        try await waveformWithRange(url, sampleCount: sampleCount).samples
    }

    /// Keep the peaks and their clock together. A video's audio track may
    /// cover only part of the enclosing asset.
    static func waveformWithRange(_ url: URL?, sampleCount: Int, narration: Bool = false) async throws
        -> (samples: [Double], range: MediaTimeRange) {
        let count = max(sampleCount, 1)
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            throw MediaAnalysisError.missingAudioTrack
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw MediaAnalysisError.missingAudioTrack
        }
        guard let trackTimeRange = await timeRange(for: track) else {
            throw MediaAnalysisError.invalidAudioTimeRange
        }
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else {
            throw MediaAnalysisError.unsupportedAudioFormat
        }

        let sampleRate = max(streamDescription.pointee.mSampleRate, 1)
        let channels = max(Int(streamDescription.pointee.mChannelsPerFrame), 1)
        try Task.checkCancellation()
        let source = WaveformSource(asset: asset, track: track)
        let samples = try await MediaWaveformWork().run { cancellation in
            try readWaveform(asset: source.asset, track: source.track, timeRange: trackTimeRange,
                             sampleRate: sampleRate, channels: channels, count: count, narration: narration,
                             cancellation: cancellation)
        }
        return (samples, trackTimeRange)
    }

    private static func readWaveform(asset: AVAsset, track: AVAssetTrack, timeRange: MediaTimeRange,
                                     sampleRate: Double, channels: Int, count: Int, narration: Bool,
                                     cancellation: ExportCancellationLatch) throws -> [Double] {
        if cancellation.isRequested { throw CancellationError() }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaAnalysisError.cannotReadAudio }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaAnalysisError.readerFailed(reader.error?.localizedDescription ?? "无法开始读取")
        }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }

        var accumulator = TimestampedWaveformAccumulator(
            timeRange: timeRange,
            sampleCount: count
        )
        while reader.status == .reading {
            let keepGoing = try autoreleasepool { () -> Bool in
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return false }
                if cancellation.isRequested { throw CancellationError() }
                let presentationTime = sampleBuffer.presentationTimeStamp.seconds
                guard presentationTime.isFinite else { return true }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                var lengthAtOffset = 0
                var totalLength = 0
                var pointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &pointer
                )
                guard status == kCMBlockBufferNoErr, let pointer, totalLength >= MemoryLayout<Int16>.size else {
                    return true
                }

                let rawBuffer = UnsafeRawBufferPointer(start: pointer, count: totalLength)
                let pcm = rawBuffer.bindMemory(to: Int16.self)
                try accumulator.record(
                    interleavedPCM: pcm,
                    channels: channels,
                    sampleRate: sampleRate,
                    startingAt: presentationTime
                )
                return true
            }
            if !keepGoing { break }
        }

        if reader.status == .failed {
            throw MediaAnalysisError.readerFailed(reader.error?.localizedDescription ?? "未知错误")
        }
        if cancellation.isRequested { throw CancellationError() }
        return narration ? accumulator.peaks.map(TimestampedWaveformAccumulator.narrationAmplitude) : accumulator.normalizedSamples
    }

    private static func timeRange(for track: AVAssetTrack?) async -> MediaTimeRange? {
        guard let track,
              let range = try? await track.load(.timeRange),
              range.start.isNumeric,
              range.duration.isNumeric else { return nil }
        return MediaTimeRange(
            start: range.start.seconds,
            duration: range.duration.seconds
        )
    }
}
