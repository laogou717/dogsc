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
        // A document-anchored sampling grid keeps the same pictures under
        // the pointer as the buffered viewport advances. Do one linear pass.
        let pitch: CGFloat = 96
        var tiles: [Tile] = []
        var start = x
        var index = range.lowerBound
        while start < end {
            var stop = min(end, (floor(start / pitch) + 1) * pitch)
            // Avoid a minuscule first tile when a band starts just before
            // the next grid line. Neighbouring samples must have distinct IDs.
            if stop - start < pitch / 3 { stop = min(stop + pitch, end) }
            if stop <= start || end - stop < pitch / 3 { stop = end }
            let middle = (start + stop) * 0.5
            while index + 1 < range.upperBound && segments[index].outputEnd * scale <= middle { index += 1 }
            tiles.append(Tile(index: index, start: start - x, width: stop - start))
            start = stop
        }
        for index in range { compact.insert(segments[index].id) }
        let cuts: [CGFloat] = range.dropFirst().map { CGFloat(segments[$0].outputStart) * scale - x }
        bands.append(Band(range: range, start: x, width: end - x, tiles: tiles, cuts: cuts))
    }
}
