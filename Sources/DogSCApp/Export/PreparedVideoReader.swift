import AVFoundation
import Foundation
import RecorderCore

/// Reads independent GOPs in decode order. MP4 edit lists can add an initial
/// PTS offset, empty marker buffers and negative DTS. Only real video samples
/// go to the destination; its one edit list is written by AVAssetWriter.
final class PreparedVideoReader {
    private struct Track {
        let file: PreparedVideoFile
        let asset: AVURLAsset
        let track: AVAssetTrack
        let frameCount: Int
        let section: CMTimeRange?
        let expectedOrigin: CMTime?
    }

    let format: CMFormatDescription
    private let tracks: [Track]
    private let schedule: OutputFrameSchedule
    private let decodeLead: CMTime
    private var index = 0
    private var reader: ExportSampleReader?
    private var origin = CMTime.invalid
    private var received = 0
    private var seen: [Bool] = []
    private var previousSourceDTS = CMTime.invalid

    private static var invalid: VideoExporterError { .exportFailed("预处理片段与当前成片不匹配") }

    init(files: [PreparedVideoFile], schedule: OutputFrameSchedule) async throws {
        var tracks: [Track] = []
        var hint: CMFormatDescription?
        var decodeLead = CMTime.zero
        var nextFrame = 0
        var i = 0
        while i < files.count {
            try Task.checkCancellation()
            let file = files[i]
            guard file.isIntact, file.span.firstFrame == nextFrame else { throw Self.invalid }
            nextFrame += file.span.frameCount
            i += 1
            // All leases into one unchanged run of the same movie need
            // only one sample table and one sequential reader.
            if file.embedded, let inode = file.version.fileNumber, let volume = file.version.fileSystemNumber {
                while i < files.count, files[i].embedded,
                      files[i].storedFirstFrame == file.storedFirstFrame + (nextFrame - file.span.firstFrame),
                      files[i].version.fileNumber == inode, files[i].version.fileSystemNumber == volume {
                    guard files[i].span.firstFrame == nextFrame,
                          files[i].url == file.url || files[i].isIntact else { throw Self.invalid }
                    nextFrame += files[i].span.frameCount
                    i += 1
                }
            }
            let count = nextFrame - file.span.firstFrame
            let asset = AVURLAsset(url: file.url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Self.invalid }
            let descriptions = try await track.load(.formatDescriptions)
            guard descriptions.count == 1, let description = descriptions.first else { throw Self.invalid }
            if let hint, !CMFormatDescriptionEqual(hint, otherFormatDescription: description) {
                throw Self.invalid
            }
            hint = description
            var section: CMTimeRange?
            var expectedOrigin: CMTime?
            guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder(),
                  cursor.presentationTimeStamp.isNumeric else { throw Self.invalid }
            let first = cursor.presentationTimeStamp
            let scale = OutputFrameSchedule.presentationTimescale
            // HEVC can store signed composition offsets. Its first PTS/DTS
            // pair alone then says nothing about later B-frames. Inspect only
            // the selected entries of the sample table, never their payloads.
            let offset = Int64(file.storedFirstFrame)
            if offset > 0, cursor.stepInDecodeOrder(byCount: offset) != offset { throw Self.invalid }
            for frame in 0..<count {
                if frame.isMultiple(of: 512) { try Task.checkCancellation() }
                if frame > 0, cursor.stepInDecodeOrder(byCount: 1) != 1 { throw Self.invalid }
                let pts = cursor.presentationTimeStamp - first
                let decode = CMTime(value: (offset + Int64(frame)) * schedule.ticksPerFrame, timescale: scale)
                guard pts.isNumeric else { throw Self.invalid }
                decodeLead = max(decodeLead, decode - pts)
            }
            if file.embedded {
                let start = CMTime(value: Int64(file.storedFirstFrame) * schedule.ticksPerFrame, timescale: scale)
                let duration = CMTime(value: Int64(count) * schedule.ticksPerFrame, timescale: scale)
                // AVAssetReader accepts movie time, but compressed samples
                // retain the track's edit-list offset (often two B-frames).
                section = CMTimeRange(start: start, duration: duration)
                expectedOrigin = first + start
            }
            tracks.append(Track(file: file, asset: asset, track: track, frameCount: count,
                                section: section, expectedOrigin: expectedOrigin))
        }
        guard let hint, nextFrame == schedule.frameCount else { throw Self.invalid }
        self.format = hint
        self.tracks = tracks
        self.schedule = schedule
        self.decodeLead = decodeLead.convertScale(OutputFrameSchedule.presentationTimescale, method: .default)
    }

    func close() {
        reader?.cancelReading()
        reader = nil
    }

    func next(cancellation: ExportCancellationLatch) throws -> CMSampleBuffer? {
        while index < tracks.count {
            let source = tracks[index]
            let span = source.file.span
            if reader == nil {
                let assetReader = try AVAssetReader(asset: source.asset)
                if let section = source.section { assetReader.timeRange = section }
                let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: nil)
                output.alwaysCopiesSampleData = false
                guard assetReader.canAdd(output) else { throw Self.invalid }
                assetReader.add(output)
                let samples = ExportSampleReader(reader: assetReader, output: output, prefetchCapacity: 8)
                guard samples.startReading() else { throw samples.error ?? Self.invalid }
                reader = samples
                received = 0
                previousSourceDTS = .invalid
                seen = Array(repeating: false, count: source.frameCount)
            }
            guard let reader else { throw Self.invalid }
            guard let sample = try reader.next(cancellation: cancellation, timeoutError: Self.invalid) else {
                guard received == source.frameCount, reader.status == .completed, source.file.isIntact else {
                    throw Self.invalid
                }
                close()
                index += 1
                continue
            }
            if sample.numSamples == 0 { continue }
            guard sample.numSamples == 1, sample.presentationTimeStamp.isNumeric,
                  let description = sample.formatDescription,
                  CMFormatDescriptionEqual(format, otherFormatDescription: description) else { throw Self.invalid }
            if received == 0 {
                guard sample.sampleAttachments.first?[.notSync] as? Bool != true else { throw Self.invalid }
                origin = sample.presentationTimeStamp
                if let expected = source.expectedOrigin, origin != expected { throw Self.invalid }
            }

            let scale = OutputFrameSchedule.presentationTimescale
            let local = sample.presentationTimeStamp - origin
            let ticks = local.convertScale(scale, method: .default)
            let position = Int(ticks.value / schedule.ticksPerFrame)
            guard ticks == local, ticks.value.isMultiple(of: schedule.ticksPerFrame),
                  seen.indices.contains(position), !seen[position] else { throw Self.invalid }
            if sample.decodeTimeStamp.isNumeric {
                guard !previousSourceDTS.isValid || sample.decodeTimeStamp > previousSourceDTS else { throw Self.invalid }
                previousSourceDTS = sample.decodeTimeStamp
            }
            // A very short patch may have fewer B-frames than its neighbors.
            // Preserve each closed GOP's presentation order, but use one decode
            // clock across the entire CFR movie to avoid duplicate DTS at joins.
            let pts = CMTime(value: Int64(span.firstFrame + position) * schedule.ticksPerFrame, timescale: scale)
            let dts = CMTime(value: Int64(span.firstFrame + received) * schedule.ticksPerFrame,
                             timescale: scale) - decodeLead
            guard dts <= pts else { throw Self.invalid }
            seen[position] = true
            received += 1
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: schedule.ticksPerFrame, timescale: scale),
                presentationTimeStamp: pts, decodeTimeStamp: dts)
            var rebased: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleBufferOut: &rebased)
            guard status == noErr, let rebased else { throw Self.invalid }
            return rebased
        }
        return nil
    }
}
