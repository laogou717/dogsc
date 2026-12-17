import AVFoundation
import Foundation

/// Only the playback composition shares tracks. AVPlayer has to drain and
/// re-prime every track after a pause, even when it contains only future audio.
/// Keep source analysis, edit IDs and the export composition independent.
struct PreviewAudioLayout {
    let composition: AVMutableComposition
    let mixBundle: TimelineCompositionBundle

    /// Plan on the unmodified edit tracks so unshared clips never need
    /// decoding just to find out whether a lane can be saved.
    static func sharedLanes(_ bundle: TimelineCompositionBundle, normalized: Bool) -> [[CMPersistentTrackID]] {
        guard bundle.externalAudio.count > 1 else { return [] }
        struct Lane {
            var ids: [CMPersistentTrackID]
            var end: CMTime
        }
        var lanes: [Lane] = []
        // Raw playback normally has no preparation cost. Bound additional
        // source PCM to ten minutes (~220 MiB), counting repeated cuts once.
        var remaining: TimeInterval = 600
        var admitted = Set<URL>()
        for item in bundle.externalAudio.sorted(by: { $0.clip.timing.startTime < $1.clip.timing.startTime }) {
            let track = item.track
            guard item.clip.videoOrigin?.isRecordingSound != true, item.clip.playbackRate == 1,
                  let segment = track.segments.last, !segment.isEmpty,
                  track.segments.dropLast().allSatisfy(\.isEmpty) else { continue }
            if !normalized {
                guard let url = segment.sourceURL, let cost = item.sourceEnd, cost > 0 else { continue }
                if !admitted.contains(url) {
                    guard cost <= min(remaining, 120) else { continue }
                    admitted.insert(url)
                    remaining -= cost
                }
            }
            let range = segment.timeMapping.target
            // Reserve the whole envelope even for a truncated source.
            let start = CMTime(seconds: item.clip.timing.startTime, preferredTimescale: 48_000)
            let end = max(range.end, CMTime(seconds: item.clip.timing.endTime, preferredTimescale: 48_000))
            if let index = lanes.firstIndex(where: { $0.end < min(start, range.start) }) {
                lanes[index].ids.append(track.trackID)
                lanes[index].end = end
            } else {
                lanes.append(Lane(ids: [track.trackID], end: end))
            }
        }
        return lanes.filter { $0.ids.count > 1 }.map(\.ids)
    }

    // Call only after all participating tracks are uniform PCM. Sharing
    // a decoder across compressed files can change AAC priming at a join.
    static func compact(_ source: AVMutableComposition, bundle: TimelineCompositionBundle,
                        lanes: [[CMPersistentTrackID]]) -> Self? {
        guard !lanes.isEmpty, let copy = source.mutableCopy() as? AVMutableComposition else { return nil }
        var remapped: [CMPersistentTrackID: AVMutableCompositionTrack] = [:]
        for ids in lanes {
            guard let first = ids.first, let target = copy.track(withTrackID: first) else { return nil }
            var segments: [AVCompositionTrackSegment] = target.segments
            for id in ids.dropFirst() {
                guard let replaced = copy.track(withTrackID: id), let segment = replaced.segments.last,
                      !segment.isEmpty, let previous = segments.last?.timeMapping.target.end,
                      previous < segment.timeMapping.target.start else { return nil }
                let gap = CMTimeRange(start: previous, end: segment.timeMapping.target.start)
                segments.append(AVCompositionTrackSegment(timeRange: gap))
                segments.append(segment)
                copy.removeTrack(replaced)
            }
            do { try target.validateSegments(segments) } catch { return nil }
            target.segments = segments
            for id in ids { remapped[id] = target }
        }
        var inputs = bundle
        inputs.externalAudio = bundle.externalAudio.map { item in
            guard let track = remapped[item.track.trackID] else { return item }
            return TimelineExternalAudioTrack(track: track, clip: item.clip, speech: item.speech)
        }
        return Self(composition: copy, mixBundle: inputs)
    }
}
