import Accelerate
import AVFoundation
import Darwin
import Foundation

/// Immutable, processed original audio. Its clock and lease survive every cut.
final class PreparedAudioSource: @unchecked Sendable {
    let url: URL
    let originalRange: CMTimeRange
    let peak: Float
    let profile: AudioLoudnessAnalyzer.Profile
    private let directory: URL
    private let persistent: Bool
    private let lease: Int32?

    private init(url: URL, range: CMTimeRange, peak: Float,
                 profile: AudioLoudnessAnalyzer.Profile, directory: URL, persistent: Bool = false, lease: Int32? = nil) {
        self.url = url
        originalRange = range
        self.peak = peak
        self.profile = profile
        self.directory = directory
        self.persistent = persistent
        self.lease = lease
    }
    deinit {
        if let lease { close(lease) }
        if !persistent { try? FileManager.default.removeItem(at: directory) }
    }

    private struct Metadata: Codable {
        let version: Int
        let key: AudioSourceKey
        let start: Int64
        let startScale: Int32
        let duration: Int64
        let durationScale: Int32
        let bytes: Int64
        let peak: Float
        let profile: AudioLoudnessAnalyzer.Profile
    }

    static func restore(_ key: AudioSourceKey, at directory: URL) -> PreparedAudioSource? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("metadata.json")),
              let metadata = try? JSONDecoder().decode(Metadata.self, from: data),
              metadata.version == AudioSourceDiskCache.formatVersion, metadata.key == key,
              metadata.startScale > 0, metadata.durationScale > 0, metadata.duration > 0,
              metadata.peak.isFinite, metadata.peak >= 0,
              metadata.profile.calibrationGain.isFinite, metadata.profile.calibrationGain >= 1,
              let bytes = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("source.caf").path)[.size] as? NSNumber)?.int64Value,
              bytes == metadata.bytes, let lease = try? AudioSourceDiskCache.sharedLease(at: directory) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
        return PreparedAudioSource(url: directory.appendingPathComponent("source.caf"),
            range: CMTimeRange(start: CMTime(value: metadata.start, timescale: metadata.startScale),
                duration: CMTime(value: metadata.duration, timescale: metadata.durationScale)),
            peak: metadata.peak, profile: metadata.profile, directory: directory, persistent: true, lease: lease)
    }

    func publish(_ key: AudioSourceKey, to destination: URL) throws -> PreparedAudioSource {
        let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let metadata = Metadata(version: AudioSourceDiskCache.formatVersion, key: key,
            start: originalRange.start.value, startScale: originalRange.start.timescale,
            duration: originalRange.duration.value, durationScale: originalRange.duration.timescale,
            bytes: bytes, peak: peak, profile: profile)
        try JSONEncoder().encode(metadata).write(to: directory.appendingPathComponent("metadata.json"), options: .atomic)
        let lease = try AudioSourceDiskCache.sharedLease(at: directory)
        do { try FileManager.default.moveItem(at: directory, to: destination) }
        catch { close(lease); throw error }
        return PreparedAudioSource(url: destination.appendingPathComponent("source.caf"), range: originalRange,
            peak: peak, profile: profile, directory: destination, persistent: true, lease: lease)
    }

    func loadSource() async throws -> LoadedTimelineTrack {
        let loaded = try await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .audio, role: "声音")
        return LoadedTimelineTrack(asset: loaded.asset, track: loaded.track, timeRange: originalRange,
            preferredTransform: .identity, displaySize: nil)
    }

    static func render(_ key: AudioSourceKey) async throws -> PreparedAudioSource? {
        try key.validate()
        let originalURL = URL(fileURLWithPath: key.file.standardizedPath)
        let asset = AVURLAsset(url: originalURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first(where: { $0.trackID == key.trackID })
        else { throw VideoExporterError.exportFailed("找不到声音轨道") }
        let range = try await track.load(.timeRange)
        try Task.checkCancellation()
        let directory = AudioWorkspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent("source.caf")
        let cancellation = ExportCancellationLatch()
        return try await withTaskCancellationHandler {
            do {
                var profile: AudioLoudnessAnalyzer.Profile
                if key.boostsLoudness {
                    // Measure loudness directly in memory (zero disk writes) so
                    // normalized sources write the uncompressed .caf file ONCE
                    // instead of writing, rereading, and rewriting gigabytes.
                    profile = try measureLoudness(asset: asset, track: track, range: range,
                        calibration: key.calibration ?? .voice, cancellation: cancellation)
                } else {
                    profile = .unity
                }
                let levels = try decodeAndWrite(
                    asset: asset,
                    track: track,
                    range: range,
                    to: outputURL,
                    gain: profile.calibrationGain,
                    cancellation: cancellation
                )
                try Task.checkCancellation()
                try key.validate()
                if key.calibration == .system { profile.originalPeak = levels.inputPeak }
                return PreparedAudioSource(url: outputURL, range: range, peak: levels.peak, profile: profile, directory: directory)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        } onCancel: { cancellation.request() }
    }

    private static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 2,
        interleaved: true
    )!

    private static func measureLoudness(
        asset: AVURLAsset,
        track: AVAssetTrack,
        range: CMTimeRange,
        calibration: AudioLoudnessAnalyzer.Calibration,
        cancellation: ExportCancellationLatch
    ) throws -> AudioLoudnessAnalyzer.Profile {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmFormat.settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let samples = ExportSampleReader(reader: reader, output: output, prefetchCapacity: 8)
        guard samples.startReading() else { throw samples.error ?? VideoExporterError.exportFailed("声音读取失败") }
        defer { samples.cancelReading() }

        let meter = AudioLoudnessAnalyzer.Meter()
        let total = Int64((range.end.seconds * 48_000).rounded(.up))
        var cursor: Int64 = 0
        var buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 65_536)!
        while true {
            let keepGoing = try autoreleasepool { () -> Bool in
                guard let sample = try samples.next(
                    cancellation: cancellation,
                    timeoutError: VideoExporterError.exportFailed("声音读取超时")
                ) else {
                    return false
                }
                try Task.checkCancellation()
                let start = Int64((sample.presentationTimeStamp.seconds * 48_000).rounded())
                if start > cursor { cursor = min(start, total) }
                let skip = max(cursor - start, 0)
                let count = min(Int64(sample.numSamples) - skip, total - cursor)
                guard count > 0 else { return true }
                if buffer.frameCapacity < count {
                    buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count))!
                }
                buffer.frameLength = AVAudioFrameCount(count)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sample,
                    at: Int32(skip),
                    frameCount: Int32(count),
                    into: buffer.mutableAudioBufferList
                )
                guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
                meter.consume(buffer)
                cursor += count
                return true
            }
            if !keepGoing { break }
        }
        if cancellation.isRequested { throw VideoExporterError.cancelled }
        guard samples.status == .completed else { throw samples.error ?? VideoExporterError.exportFailed("声音读取未完成") }
        return meter.profile(for: calibration)
    }

    private static func decodeAndWrite(
        asset: AVURLAsset,
        track: AVAssetTrack,
        range: CMTimeRange,
        to url: URL,
        gain: Float,
        cancellation: ExportCancellationLatch
    ) throws -> (peak: Float, inputPeak: Float?) {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmFormat.settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let samples = ExportSampleReader(reader: reader, output: output, prefetchCapacity: 8)
        guard samples.startReading() else { throw samples.error ?? VideoExporterError.exportFailed("声音读取失败") }
        defer { samples.cancelReading() }

        let file = try AVAudioFile(forWriting: url, settings: pcmFormat.settings, commonFormat: .pcmFormatFloat32, interleaved: true)
        let processor = gain > 1 ? AudioSourceProcessor(gain: gain) : nil
        let silenceCapacity: Int64 = 65_536
        let silence = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(silenceCapacity))!
        memset(silence.mutableAudioBufferList.pointee.mBuffers.mData!, 0, Int(silenceCapacity) * 8)
        var written: Int64 = 0
        var peak: Float = 0
        var buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 65_536)!
        // A 44.1 kHz source end can fall between 48 kHz frames. Cover that
        // fractional final frame so original source ranges remain insertable.
        let total = Int64((range.end.seconds * 48_000).rounded(.up))
        func pad(to target: Int64) throws {
            while written < target {
                if cancellation.isRequested { throw VideoExporterError.cancelled }
                try Task.checkCancellation()
                let chunk = min(target - written, silenceCapacity)
                silence.frameLength = AVAudioFrameCount(chunk)
                // If the limiter envelope is mid-release from a preceding loud
                // transient, advance it across padded silence for exact parity.
                if let processor {
                    memset(silence.mutableAudioBufferList.pointee.mBuffers.mData!, 0, Int(chunk) * 8)
                    processor.process(silence)
                }
                try file.write(from: silence)
                written += chunk
            }
        }
        while true {
            let keepGoing = try autoreleasepool { () -> Bool in
                guard let sample = try samples.next(
                    cancellation: cancellation,
                    timeoutError: VideoExporterError.exportFailed("声音读取超时")
                ) else {
                    return false
                }
                try Task.checkCancellation()
                let start = Int64((sample.presentationTimeStamp.seconds * 48_000).rounded())
                try pad(to: min(max(start, 0), total))
                let skip = max(written - start, 0)
                let count = min(Int64(sample.numSamples) - skip, total - written)
                guard count > 0 else { return true }
                if buffer.frameCapacity < count {
                    buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count))!
                }
                buffer.frameLength = AVAudioFrameCount(count)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sample,
                    at: Int32(skip),
                    frameCount: Int32(count),
                    into: buffer.mutableAudioBufferList
                )
                guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
                processor?.process(buffer)
                var blockPeak: Float = 0
                vDSP_maxmgv(
                    buffer.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self),
                    1,
                    &blockPeak,
                    vDSP_Length(count * 2)
                )
                peak = max(peak, blockPeak)
                try file.write(from: buffer)
                written += count
                return true
            }
            if !keepGoing { break }
        }
        if cancellation.isRequested { throw VideoExporterError.cancelled }
        guard samples.status == .completed else { throw samples.error ?? VideoExporterError.exportFailed("声音读取未完成") }
        try pad(to: total)
        return (peak, processor?.inputPeak)
    }
}
