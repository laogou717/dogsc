import Accelerate
import AVFoundation
import Foundation
import RecorderCore

/// Keeps either the private PCM workspace or the lease on a finished AAC
/// track alive until the writer has consumed its final sample.
final class RenderedExportAudio: @unchecked Sendable {
    let url: URL
    private let directory: URL?
    let soundtrack: PreparedVideoFile?

    private init(url: URL, directory: URL) {
        self.url = url
        self.directory = directory
        soundtrack = nil
    }

    init(soundtrack: PreparedVideoFile) {
        url = soundtrack.url
        directory = nil
        self.soundtrack = soundtrack
    }

    deinit {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func loadSource() async throws -> LoadedTimelineTrack {
        try await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .audio, role: "成片声音")
    }

    private static let renderQueue = DispatchQueue(
        label: "cn.laogou.dogsc.export-audio-render",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private struct SendablePrepared: @unchecked Sendable {
        let value: PreparedTimelineAudio
    }

    static func prepare(media: TimelineCompositionBundle, project: RecorderProject,
                        outputRange: MediaTimeRange? = nil, normalizesLoudness: Bool = true,
                        includeExternalAudio: Bool = true, cache: AudioSourceCache = .shared,
                        pacer: ExportPreparationPacer? = nil,
                        isolation: isolated (any Actor)? = #isolation) async throws -> RenderedExportAudio? {
        try await pacer?.waitForBudget()
        let prepared = try await PreparedTimelineAudio.prepare(media, normalized: normalizesLoudness, cache: cache)
        guard !prepared.tracks(includeExternalAudio: includeExternalAudio).isEmpty else { return nil }
        let preparedBox = SendablePrepared(value: prepared)
        let directory = AudioWorkspace.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("export.caf")
        let cancellation = ExportCancellationLatch()
        let range = outputRange ?? MediaTimeRange(start: 0, duration: media.plan.outputDuration)!
        return try await withTaskCancellationHandler {
            do {
                let finalURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                    renderQueue.async(qos: pacer == nil ? .userInitiated : .utility, flags: .enforceQoS) {
                        do {
                            let gain = try renderMix(
                                prepared: preparedBox.value,
                                project: project,
                                includeExternalAudio: includeExternalAudio,
                                range: range,
                                to: url,
                                pacer: pacer,
                                cancellation: cancellation
                            )
                            if abs(gain - 1) > 0.000_1 {
                                let adjusted = directory.appendingPathComponent("programme.caf")
                                try applyGain(gain, to: url, output: adjusted, pacer: pacer, cancellation: cancellation)
                                try? FileManager.default.removeItem(at: url)
                                continuation.resume(returning: adjusted)
                            } else {
                                continuation.resume(returning: url)
                            }
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                try Task.checkCancellation()
                return RenderedExportAudio(url: finalURL, directory: directory)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        } onCancel: { cancellation.request() }
    }

    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000, channels: 2, interleaved: true)!

    private static func renderMix(prepared: PreparedTimelineAudio, project: RecorderProject, includeExternalAudio: Bool,
                                  range: MediaTimeRange, to url: URL, pacer: ExportPreparationPacer?,
                                  cancellation: ExportCancellationLatch) throws -> Float {
        let meter = includeExternalAudio && project.audio.matchExportLoudness
            ? AudioLoudnessAnalyzer.ProgrammeMeter() : nil
        let reader = try AVAssetReader(asset: prepared.composition)
        reader.timeRange = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: range.end, preferredTimescale: 48_000))
        // Read automation from its origin. AVAssetReader ramps from its
        // initial volume on a partial read; seeking directly into a muted
        // segment can otherwise leak the first few milliseconds of sound.
        let output = AVAssetReaderAudioMixOutput(audioTracks: prepared.tracks(includeExternalAudio: includeExternalAudio),
            audioSettings: format.settings)
        output.audioMix = prepared.mix(audio: project.audio, overrides: project.timeline.primarySegmentAudioOverrides,
            externalClips: project.timeline.programAudioClips(audio: project.audio), speech: project.timeline.speechForDucking,
            includeExternalAudio: includeExternalAudio)
        output.audioTimePitchAlgorithm = .spectral
        guard reader.canAdd(output) else { throw failure("无法准备成片混音") }
        reader.add(output)
        let samples = ExportSampleReader(reader: reader, output: output, prefetchCapacity: 8)
        guard samples.startReading() else { throw samples.error ?? failure("无法读取成片混音") }
        defer { samples.cancelReading() }
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatFloat32, interleaved: true)
        let silenceCapacity: Int64 = 65_536
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(silenceCapacity))!
        memset(silence.mutableAudioBufferList.pointee.mBuffers.mData!, 0, Int(silenceCapacity) * 8)
        let totalFrames = Int64((range.duration * 48_000).rounded())
        var written: Int64 = 0
        var buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536)!
        func pad(to target: Int64) throws {
            while written < target {
                if let pacer, !pacer.waitForFrame(cancellation) { throw VideoExporterError.cancelled }
                if cancellation.isRequested { throw VideoExporterError.cancelled }
                try Task.checkCancellation()
                silence.frameLength = AVAudioFrameCount(min(target - written, silenceCapacity))
                meter?.consume(silence)
                try file.write(from: silence)
                written += Int64(silence.frameLength)
            }
        }
        while true {
            if let pacer, !pacer.waitForFrame(cancellation) { throw VideoExporterError.cancelled }
            let keepGoing = try autoreleasepool { () -> Bool in
                guard let sample = try samples.next(
                    cancellation: cancellation,
                    timeoutError: failure("成片混音读取超时，导出已停止。")
                ) else {
                    return false
                }
                if cancellation.isRequested { throw VideoExporterError.cancelled }
                let timestamp = sample.presentationTimeStamp.seconds
                guard timestamp.isFinite else { throw failure("成片声音时间戳无效") }
                let start = Int64(((timestamp - range.start) * 48_000).rounded())
                // Preserve leading/internal silence, selected-range offsets and
                // partial first buffers instead of concatenating decoded packets.
                try pad(to: min(max(start, 0), totalFrames))
                let skip = max(written - start, 0)
                let count = min(Int64(sample.numSamples) - skip, totalFrames - written)
                guard count > 0 else { return true }
                if buffer.frameCapacity < count {
                    buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                }
                buffer.frameLength = AVAudioFrameCount(count)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample,
                    at: Int32(skip), frameCount: Int32(count), into: buffer.mutableAudioBufferList)
                guard status == noErr else { throw failure("无法读取成片 PCM 声音：\(status)") }
                meter?.consume(buffer)
                try file.write(from: buffer)
                written += count
                return true
            }
            if !keepGoing { break }
        }
        if cancellation.isRequested { throw VideoExporterError.cancelled }
        guard samples.status == .completed else { throw samples.error ?? failure("成片混音读取未完成") }
        try pad(to: totalFrames)
        guard let meter else { return 1 }
        // A silent capture can still contain many generated accents. If
        // those alone account for the peak, leave the user’s quiet mix alone.
        // Allow a little headroom for 24 → 48 kHz sample reconstruction.
        let accent = prepared.interactionPeak(for: project.audio.soundMix, in: range)
        if accent > 0, meter.peak <= accent * 1.08 { return min(meter.gain, 1) }
        return meter.gain
    }

    /// Only the opt-in final mix needs this pass. Reuse the already rendered
    /// PCM without reopening sources, changing edits or loading a movie into RAM.
    private static func applyGain(_ gain: Float, to source: URL, output: URL,
                                  pacer: ExportPreparationPacer?, cancellation: ExportCancellationLatch) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: true)
        let file = try AVAudioFile(forWriting: output, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: true)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
            throw failure("无法准备成片混音")
        }
        var multiplier = gain
        while input.framePosition < input.length {
            if cancellation.isRequested || pacer?.waitForFrame(cancellation) == false { throw VideoExporterError.cancelled }
            try input.read(into: buffer)
            guard buffer.frameLength > 0, let data = buffer.mutableAudioBufferList.pointee.mBuffers.mData else {
                throw failure("无法读取成片混音")
            }
            let samples = data.assumingMemoryBound(to: Float.self)
            vDSP_vsmul(samples, 1, &multiplier, samples, 1, vDSP_Length(buffer.frameLength) * 2)
            try file.write(from: buffer)
        }
    }

    private static func failure(_ message: String) -> VideoExporterError { .exportFailed(message) }
}
