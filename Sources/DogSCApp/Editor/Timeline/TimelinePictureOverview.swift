import CoreGraphics
import RecorderCore
import Foundation

/// At fit-to-window scale a row of 2–10 point clips otherwise consists of
/// hundreds of vertical slivers of unrelated thumbnails. Share the filmstrip
/// between adjacent short clips. Selection, menus, waveforms and edits keep
/// their exact original time intervals.
struct TimelinePictureOverview {
    struct Tile: Identifiable {
        var id: Int { index }
        let index: Int
        let start: CGFloat
        let width: CGFloat
    }

    struct Band: Identifiable {
        var id: Int { first }
        var first: Int { range.lowerBound }
        let range: Range<Int>
        let start: CGFloat
        let width: CGFloat
        let tiles: [Tile]
        let cuts: [CGFloat]
    }

    private(set) var bands: [Band] = []
    private(set) var compact: Set<UUID> = []

    init(segments: [ResolvedRecordingSegment], visible: [Int], pointsPerSecond scale: CGFloat,
         excluding: Set<UUID> = []) {
        guard visible.count >= 4, scale.isFinite, scale > 0 else { return }
        var run: Range<Int>?
        for index in visible {
            let segment = segments[index]
            let narrow = segment.outputDuration * scale < 24 && !excluding.contains(segment.id)
            if let range = run, !narrow || range.upperBound != index {
                append(range, segments: segments, scale: scale)
                run = nil
            }
            if narrow { run = (run?.lowerBound ?? index)..<(index + 1) }
        }
        if let range = run { append(range, segments: segments, scale: scale) }
    }

    private mutating func append(_ range: Range<Int>, segments: [ResolvedRecordingSegment], scale: CGFloat) {
        guard range.count >= 4 else { return }
        let x: CGFloat = segments[range.lowerBound].outputStart * scale
        let end: CGFloat = segments[range.upperBound - 1].outputEnd * scale
        guard x.isFinite, end.isFinite, end > x else { return }
        // Pick in media time, then convert to points. At a cut, computing
        // a midpoint in points can round to different sides of the boundary
        // during a fractional zoom, changing the picture on every frame.
        let pitch = pow(2.0, (log2(96.0 / Double(scale))).rounded())
        let limit = segments[range.upperBound - 1].outputEnd
        var tiles: [Tile] = []
        var start = segments[range.lowerBound].outputStart
        var index = range.lowerBound
        while start < limit {
            var stop = min(limit, (floor(start / pitch) + 1) * pitch)
            // Merge a short first or last sample into its neighbour. This
            // also keeps the selected clip identities unique inside a band.
            if stop - start < pitch / 3 { stop = min(stop + pitch, limit) }
            if stop <= start || limit - stop < pitch / 3 { stop = limit }
            let middle = (start + stop) * 0.5
            while index + 1 < range.upperBound && segments[index].outputEnd <= middle { index += 1 }
            let left = CGFloat(start) * scale - x
            let right = CGFloat(stop) * scale - x
            tiles.append(Tile(index: index, start: left, width: right - left))
            start = stop
        }
        for index in range { compact.insert(segments[index].id) }
        let cuts: [CGFloat] = range.dropFirst().map { CGFloat(segments[$0].outputStart) * scale - x }
        bands.append(Band(range: range, start: x, width: end - x, tiles: tiles, cuts: cuts))
    }
}
