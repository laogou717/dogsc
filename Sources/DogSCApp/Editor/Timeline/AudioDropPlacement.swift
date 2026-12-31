import Foundation
import RecorderCore

enum AudioDropPlacement {
    struct UnavailableRange: LocalizedError {
        var errorDescription: String? { appLocalized("音频选段超出了文件时长，请重新选取。") }
    }

    static func sourceSpan(_ marks: ClosedRange<Double>?, duration: Double) throws -> ClosedRange<Double> {
        guard duration.isFinite, duration > 0 else { throw UnavailableRange() }
        guard let marks else { return 0...duration }
        let start = max(0, marks.lowerBound), end = min(duration, marks.upperBound)
        guard marks.lowerBound.isFinite, marks.upperBound.isFinite, start < end else { throw UnavailableRange() }
        return start...end
    }

    static func timing(at time: Double, length: Double?, duration: Double) -> OverlayTiming {
        let start = min(max(time, 0), max(0, duration - min(0.25, length ?? 0.25)))
        return OverlayTiming(startTime: start, duration: min(length ?? duration, duration - start))
    }

    static func newLane(after lanes: [Int], locks: [TimelineTrackLock]) -> Int {
        var next = (lanes.max() ?? -1) + 1
        while locks.contains(.audio(next)) { next += 1 }
        return next
    }

    static func lane(for timing: OverlayTiming, preferred: Int?, clips: [AudioClip],
                     locks: [TimelineTrackLock]) -> Int {
        let occupied = Set(clips.compactMap { clip -> Int? in
            clip.timing.startTime < timing.endTime && timing.startTime < clip.timing.endTime ? clip.lane : nil
        })
        func free(_ n: Int) -> Bool { !occupied.contains(n) && !locks.contains(.audio(n)) }
        if let preferred, free(preferred) { return preferred }
        let lanes = clips.map(\.lane)
        return lanes.filter(free).min() ?? newLane(after: lanes, locks: locks)
    }
}
