import Foundation
import RecorderCore

/// Candidate ranges live on the destination frame grid. Only allow exact
/// translation. Rounding a half-frame trim to a whole frame changes pixels.
struct PreparedVideoReuse {
    struct Range: Hashable {
        let first: Int
        let count: Int

        init(_ first: Int, _ count: Int) {
            self.first = first
            self.count = count
        }
    }
    typealias Address = PreparedVideoKey.Address
    typealias Part = PreparedVideoPlan.Part

    private(set) var placements: [Range: [Address]] = [:]

    init(history: [String: PreparedVideoLayout], segments: [ResolvedRecordingSegment],
         fps: Int, total: Int) throws {
        var anchors: [String: [Address]] = [:]
        for (id, layout) in history where layout.isValid && layout.fps == fps {
            guard let anchor = layout.anchor, anchor.time.isFinite, anchor.time >= 0 else { continue }
            anchors[anchor.source, default: []].append(Address(id: id, layout: layout))
        }
        for source in anchors.keys {
            anchors[source]?.sort { ($0.layout.anchor?.time ?? 0) < ($1.layout.anchor?.time ?? 0) }
        }
        // A loop may repeat the same source range hundreds of times. Avoid
        // materializing every pair of occurrences on every timeline edit.
        // The regular grid and already verified candidates remain available.
        var attempts = max(4096, (history.count + segments.count) * 8)
        for segment in segments {
            try Task.checkCancellation()
            guard let prior = anchors[PreparedVideoLayout.Anchor.source(of: segment)] else { continue }
            var lo = 0, hi = prior.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if (prior[mid].layout.anchor?.time ?? 0) < segment.sourceStart - 1e-9 { lo = mid + 1 }
                else { hi = mid }
            }
            for address in prior[lo...] {
                guard let anchor = address.layout.anchor, anchor.time < segment.sourceEnd + 1e-9 else { break }
                guard attempts > 0 else { return }
                attempts -= 1
                if attempts.isMultiple(of: 256) { try Task.checkCancellation() }
                let local = (anchor.time - segment.sourceStart) / segment.playbackRate
                let frame = (segment.outputStart + local) * Double(fps)
                guard frame.isFinite, frame.rounded() >= 0, frame.rounded() <= Double(total - address.layout.count),
                      abs(frame - frame.rounded()) < 1e-6 else { continue }
                let range = Range(Int(frame.rounded()), address.layout.count)
                placements[range, default: []].append(address)
            }
        }
    }

    /// An older whole section, its refined pieces and an indexed movie can
    /// overlap. Maximize covered frames, breaking ties in favour of fewer
    /// reads. Greedily taking the longest interval can lose both neighbours.
    static func best(_ candidates: [Part]) -> [Part] {
        func end(_ part: Part) -> Int { part.span.firstFrame + part.span.frameCount }
        let sorted = candidates.sorted {
            if end($0) != end($1) { return end($0) < end($1) }
            return $0.span.firstFrame < $1.span.firstFrame
        }
        var previous = [Int](repeating: -1, count: sorted.count)
        var best = [(frames: 0, reads: 0)]
        for (i, part) in sorted.enumerated() {
            var lo = 0, hi = i
            while lo < hi {
                let mid = (lo + hi) / 2
                if end(sorted[mid]) <= part.span.firstFrame { lo = mid + 1 } else { hi = mid }
            }
            let frames = best[lo].frames + part.span.frameCount
            let reads = best[lo].reads + 1
            if frames > best[i].frames || (frames == best[i].frames && reads < best[i].reads) {
                previous[i] = lo
                best.append((frames, reads))
            } else {
                best.append(best[i])
            }
        }
        var selected: [Part] = []
        var i = sorted.count
        while i > 0 {
            i -= 1
            if previous[i] >= 0 {
                selected.append(sorted[i])
                i = previous[i]
            }
        }
        return selected.reversed()
    }
}
