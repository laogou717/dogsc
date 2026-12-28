import AVFoundation
import Foundation
import RecorderCore

/// Sparse, read-only screen evidence for the longest pauses on one page.
/// A quiet microphone does not mean the viewer has nothing to watch.
struct SpeechScreenReview: Sendable {
    struct Sample: Equatable, Sendable {
        let url: URL
        let time: Double
        let tolerance: Double
        let segment: UUID
        let sourceBounds: Range<Double>

        func accepts(_ actual: Double) -> Bool {
            // AVFoundation reports when the displayed sample began. A held
            // frame (e.g. a 1 fps still) may predate the requested instant by
            // more than the seek tolerance. Never use one outside this slice.
            sourceBounds.contains(actual) && actual <= time + tolerance + 1.0 / 60_000
        }
    }
    struct Job: Equatable, Sendable {
        let pause: Int
        let start: Double
        let end: Double
        let clicks: Int
        let frames: [Sample]
    }
    struct Result: Sendable {
        let job: Job
        let changes: [Double]
        var summary: [String: Any] {
            let peak = changes.max() ?? 0
            let moving = changes.filter { $0 >= 0.025 }.count
            let status: String
            if moving >= 2 { status = "changing" }
            else if job.clicks > 0 || peak >= 0.01 { status = "interaction_or_change" }
            else if changes.count == 3 { status = "little_change" }
            else { status = "unknown" }
            return ["pauseGroup": job.pause, "start": SpeechEditAnalysis.round(job.start),
                    "end": SpeechEditAnalysis.round(job.end), "clicks": job.clicks, "screen": status,
                    "changedPercent": changes.map { ($0 * 1000).rounded() / 10 }]
        }
    }

    /// Both pause evidence and the contact sheet use the primary slice's
    /// actual output-to-source map. Never compare an image/video placeholder.
    static func sample(at time: Double, media: TimelineCompositionBundle) -> Sample? {
        guard let slice = media.plan.primary.slice(atOutputTime: time),
              let local = slice.sourceTime(atOutputTime: time) else { return nil }
        let track: LoadedTimelineTrack, offset: Double
        if let insert = slice.media {
            guard insert.stillRole == nil, let movie = media.insertedSources[insert.path] else { return nil }
            track = movie
            offset = movie.timeRange.start.seconds
        } else {
            guard let screen = media.recordingSources[slice.sourceID]?.screen else { return nil }
            track = screen
            offset = media.plan.sources[slice.sourceID]?.videoRange.start ?? 0
        }
        let sourceTime = local + offset
        let start = max(track.timeRange.start.seconds, slice.sourceStart + offset)
        let end = min(track.timeRange.end.seconds, slice.sourceStart + offset + slice.duration * slice.sourceTimeScale)
        guard sourceTime >= start, sourceTime < end else { return nil }
        return Sample(url: track.asset.url, time: sourceTime,
            tolerance: min(0.12, sourceTime - start, end - sourceTime),
            segment: slice.segmentID, sourceBounds: start..<end)
    }

    static func jobs(analysis: SpeechEditAnalysis, media: TimelineCompositionBundle,
                     from: Double, to: Double) -> [Job] {
        let pauses = analysis.acoustics.pauseGroups.enumerated().compactMap { index, gap -> (Int, Double, Double)? in
            let a = max(from, gap.start), b = min(to, gap.end)
            return b - a >= 1.5 ? (index, a, b) : nil
        }.sorted { $0.2 - $0.1 > $1.2 - $1.1 }.prefix(8)
        return pauses.sorted { $0.1 < $1.1 }.map { id, start, end in
            var clicks = 0
            for part in media.plan.pointer.segments where part.outputRange.start < end && part.outputRange.end > start {
                for event in part.track.events where event.time >= start && event.time < end
                    && event.time >= part.outputRange.start && event.time < part.outputRange.end
                    && (event.kind == .leftClick || event.kind == .rightClick) { clicks += 1 }
            }
            let frames = [0.08, 0.35, 0.65, 0.92].compactMap {
                sample(at: start + (end - start) * $0, media: media)
            }
            return Job(pause: id, start: start, end: end, clicks: clicks, frames: frames)
        }
    }

    /// Ignore cursor-size changes and compression noise. Do not compare
    /// across cuts or infer stillness from an incomplete set of samples.
    static func measure(_ jobs: [Job]) async throws -> [Result] {
        var readers: [URL: AVAssetImageGenerator] = [:]
        var results: [Result] = []
        for job in jobs {
            var previous: (UUID, [UInt8])?
            var changes: [Double] = []
            for sample in job.frames {
                try Task.checkCancellation()
                let reader = readers[sample.url] ?? AVAssetImageGenerator(asset: AVURLAsset(url: sample.url))
                readers[sample.url] = reader
                reader.maximumSize = CGSize(width: 128, height: 128)
                let tolerance = CMTime(seconds: sample.tolerance, preferredTimescale: 60000)
                reader.requestedTimeToleranceBefore = tolerance
                reader.requestedTimeToleranceAfter = tolerance
                guard let frame = try? await reader.image(at: CMTime(seconds: sample.time, preferredTimescale: 60000)),
                      sample.accepts(frame.actualTime.seconds),
                      let values = luma(frame.image) else { previous = nil; continue }
                if let (segment, last) = previous, segment == sample.segment {
                    let changed = zip(last, values).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 16 ? 1 : 0) }
                    changes.append(Double(changed) / Double(values.count))
                }
                previous = (sample.segment, values)
            }
            results.append(Result(job: job, changes: changes))
        }
        try Task.checkCancellation()
        return results
    }

    private static func luma(_ image: CGImage) -> [UInt8]? {
        let width = 80, height = 48
        var pixels = [UInt8](repeating: 0, count: width * height)
        let ok = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }
}

