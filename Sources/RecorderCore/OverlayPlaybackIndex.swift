import Foundation

/// Immutable lookup tables for one playback snapshot. They never enter the
/// saved project. Each interval is half-open; ties preserve authoring order.
public struct OverlayPlaybackIndex: Sendable, Equatable {
    struct Intervals: Sendable, Equatable {
        struct Entry: Sendable, Equatable {
            let index: Int
            let start: TimeInterval
            let end: TimeInterval
            var subtreeEnd: TimeInterval
        }
        let entries: [Entry]

        init<T>(_ items: [T], start: (T) -> TimeInterval, end: (T) -> TimeInterval) {
            var sorted = items.indices.compactMap { i -> Entry? in
                let a = start(items[i]), b = end(items[i])
                guard a < b else { return nil }
                return Entry(index: i, start: a, end: b, subtreeEnd: b)
            }.sorted { $0.start < $1.start }
            // Balanced interval tree stored in start order. A long overlay
            // must not force a backwards scan across thousands of short ones.
            func build(_ lo: Int, _ hi: Int) -> Double {
                guard lo < hi else { return -.infinity }
                let mid = (lo + hi) / 2
                let last = max(sorted[mid].end, build(lo, mid), build(mid + 1, hi))
                sorted[mid].subtreeEnd = last
                return last
            }
            _ = build(0, sorted.count)
            entries = sorted
        }

        func after(_ time: Double) -> Int {
            var lo = 0, hi = entries.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if entries[mid].start <= time { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        func matches<T>(_ items: [T], from a: Double, through b: Double) -> [T] {
            indices(from: a, through: b).map { items[$0] }
        }

        func indices(from a: Double, through b: Double) -> [Int] {
            var indices: [Int] = []
            func visit(_ lo: Int, _ hi: Int) {
                guard lo < hi else { return }
                let mid = (lo + hi) / 2
                let entry = entries[mid]
                guard entry.subtreeEnd > a else { return }
                visit(lo, mid)
                guard entry.start <= b else { return }
                if entry.end > a { indices.append(entry.index) }
                visit(mid + 1, hi)
            }
            visit(0, entries.count)
            return indices.sorted()
        }
    }

    private let animations: [AnimationClip]
    private let videos: [VideoClip]
    private let cues: [SubtitleCue]
    private let animationTimes: Intervals
    private let videoTimes: Intervals
    private let cueTimes: Intervals
    private let boundaries: [Double]

    public init(_ timeline: ProjectTimeline) {
        animations = timeline.animationClips
        videos = timeline.videoClips
        // Sorted non-overlapping subtitles already use a binary search.
        cues = timeline.subtitleCuesAreSorted ? [] : timeline.subtitleCues
        animationTimes = Intervals(animations, start: { $0.timing.startTime }, end: { $0.timing.endTime })
        videoTimes = Intervals(videos, start: timeline.videoPresentationStart, end: { $0.timing.endTime })
        cueTimes = Intervals(cues, start: { $0.timing.startTime }, end: { $0.timing.endTime })
        boundaries = (animationTimes.entries + videoTimes.entries).flatMap { [$0.start, $0.end] }.sorted()
    }

    public func matches(_ timeline: ProjectTimeline) -> Bool {
        animations == timeline.animationClips && videos == timeline.videoClips
            && (timeline.subtitleCuesAreSorted ? cues.isEmpty : cues == timeline.subtitleCues)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.animations == rhs.animations && lhs.videos == rhs.videos && lhs.cues == rhs.cues
    }

    /// A rounded playback sample must not cross a visual edit, in either direction.
    public func crossesBoundary(_ a: Double, _ b: Double) -> Bool {
        guard a != b else { return false }
        let lower = min(a, b)
        var lo = 0, hi = boundaries.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if boundaries[mid] <= lower { lo = mid + 1 } else { hi = mid }
        }
        return lo < boundaries.count && boundaries[lo] <= max(a, b)
    }

    func candidateAnimations(_ time: Double, host: Double) -> [AnimationClip] {
        animationTimes.matches(animations, from: min(time, host), through: max(time, host))
    }

    func candidateVideos(_ time: Double, host: Double) -> [VideoClip] {
        videoTimes.matches(videos, from: min(time, host), through: max(time, host))
    }

    func overlappingCues(at time: Double) -> [SubtitleCue] {
        cueTimes.matches(cues, from: time, through: time)
    }

    /// Only the nearest visible cut is eligible. Several layers can enter on
    /// the same frame, and presentation needs a first picture from each.
    public func nextVideos(after time: Double, within horizon: Double, limit: Int) -> [FrameVideoScene] {
        guard limit > 0 else { return [] }
        let i = videoTimes.after(time)
        var result: [FrameVideoScene] = []
        var cut: TimeInterval?
        for entry in videoTimes.entries[i...] {
            guard entry.start <= time + horizon, cut == nil || entry.start == cut else { break }
            let clip = videos[entry.index]
            guard clip.opacity > 0 else { continue }
            cut = entry.start
            result.append(FrameVideoScene(clip: clip, at: entry.start))
            if result.count == limit { break }
        }
        return result
    }

    public func nextVideo(after time: Double, within horizon: Double) -> FrameVideoScene? {
        nextVideos(after: time, within: horizon, limit: 1).first
    }
}
