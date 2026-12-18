import OSLog
import RecorderCore
import SwiftUI

/// Height-sized source pictures, sampled on a nested power-of-2 source-time LOD
/// grid inside the buffered viewport. Reuses nearby cached frames immediately
/// across zoom/scroll sweeps so cut-heavy timelines never flash or crawl.
struct EditorTimelineFilmstrip: View {
    let mediaSession: EditorMediaSession
    let sourceID: UUID
    let sourceStart: TimeInterval
    let sourceDuration: TimeInterval
    // nil covers the entire clip at its current layout width.
    let visibleRange: ClosedRange<CGFloat>?
    let priorityRange: ClosedRange<CGFloat>?
    let isEnabled: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.editorIsActive) private var isEditorActive
    @State private var frameSource: SourceIdentity?
    @State private var frames: [Int64: CGImage] = [:]

    private static let logger = Logger(subsystem: "cn.laogou.dogsc", category: "timeline-filmstrip")

    struct Sample: Equatable {
        let timeValue: Int64
        let toleranceValue: Int64
        /// Any already-cached frame within `coverageTicks` of `timeValue`
        /// satisfies this tile visually without launching a redundant decode.
        let coverageTicks: Int64
    }

    struct Tile {
        let index: Int
        let origin: CGFloat
        let width: CGFloat
        let sample: Sample
    }

    private struct Request: Equatable {
        let source: SourceIdentity?
        let sourceStart: TimeInterval
        let sourceDuration: TimeInterval
        let samples: [Sample]
        let priorityTimes: Set<Int64>
        let isEnabled: Bool
        let isEditorActive: Bool
    }

    private struct SourceIdentity: Equatable {
        let input: EditorMediaInput
        let timeOffset: TimeInterval
    }

    private var sourceIdentity: SourceIdentity? {
        guard let input = mediaSession.recordings.screens[sourceID] else { return nil }
        return SourceIdentity(input: input, timeOffset: mediaSession.recordings.ranges[sourceID]?.videoRange.start ?? 0)
    }

    var body: some View {
        GeometryReader { geometry in
            let tiles = visibleTiles(size: geometry.size)
            let drawingOrigin = ((tiles.first?.origin ?? 0) * displayScale).rounded() / displayScale
            let drawingEnd = tiles.last.map { $0.origin + $0.width } ?? drawingOrigin
            let source = sourceIdentity
            let cached = availableFrames(for: source)
            let request = makeRequest(tiles: tiles, source: source)
            ZStack(alignment: .topLeading) {
                Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                    guard source != nil, source == sourceIdentity else { return }
                    for tile in tiles {
                        let time = tile.sample.timeValue
                        guard let frame = nearestFrame(to: time, in: cached) else { continue }
                        draw(frame, tile: tile, origin: drawingOrigin,
                             height: size.height, context: context)
                    }
                }
                // A zoomed hour-long clip must not allocate a document-wide bitmap.
                .frame(width: max(drawingEnd - drawingOrigin, 1), height: geometry.size.height)
                .offset(x: drawingOrigin)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .task(id: request) { await load(request) }
        }
        .background(EditorTheme.panelRaised)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Selects a nested power-of-2 grid step in 600-timescale ticks so zoomed-out
    /// timestamps are a strict subset of zoomed-in timestamps (high cache reuse).
    static func lodGridTicks(secondsPerTile: TimeInterval) -> Int64 {
        let target = max(secondsPerTile * 0.75, 0.25)
        let steps: [TimeInterval] = [32, 16, 8, 4, 2, 1, 0.5, 0.25]
        for step in steps where step <= target {
            return Int64((step * 600).rounded())
        }
        return 150 // 0.25 s
    }

    static func hasCoveringFrame(for sample: Sample, in decoded: [Int64: CGImage]) -> Bool {
        if decoded[sample.timeValue] != nil { return true }
        guard sample.coverageTicks > 0 else { return false }
        for key in decoded.keys {
            if abs(key - sample.timeValue) <= sample.coverageTicks {
                return true
            }
        }
        return false
    }

    private func visibleTiles(size: CGSize) -> [Tile] {
        Self.tiles(size: size, sourceSize: mediaSession.sourceDisplaySize(for: sourceID),
                   sourceStart: sourceStart, sourceDuration: sourceDuration, visibleRange: visibleRange)
    }

    static func tiles(size: CGSize, sourceSize: CGSize?, sourceStart: Double, sourceDuration: Double,
                      visibleRange: ClosedRange<CGFloat>?) -> [Tile] {
        guard size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0,
              sourceStart.isFinite, sourceDuration.isFinite, sourceDuration > 0
        else { return [] }
        let visibleRange = visibleRange ?? 0...size.width
        guard visibleRange.upperBound > 0, visibleRange.lowerBound < size.width else { return [] }
        let sourceSize = sourceSize ?? CGSize(width: 1920, height: 1080)
        let aspect = sourceSize.width.isFinite && sourceSize.height.isFinite
            && sourceSize.width > 0 && sourceSize.height > 0
            ? sourceSize.width / sourceSize.height : 16.0 / 9.0
        // Full tiles follow the source aspect. Short clips/tails crop the same
        // full-height picture horizontally instead of shrinking its height.
        let tileWidth = max(size.height * aspect, 40)
        let first = max(Int(floor(max(visibleRange.lowerBound, 0) / tileWidth)), 0)
        let end = Int(ceil(min(visibleRange.upperBound, size.width) / tileWidth))
        guard end > first else { return [] }
        let firstTimeValue = Int64(ceil(sourceStart * 600))
        let lastTimeValue = max(firstTimeValue, Int64(floor((sourceStart + sourceDuration) * 600)) - 1)
        let secondsPerTile = sourceDuration * Double(tileWidth / size.width)
        let gridTicks = Self.lodGridTicks(secondsPerTile: secondsPerTile)
        let coverageTicks = max(Int64((secondsPerTile * 0.45 * 600).rounded()), 120)
        return (first..<end).map { index in
            let origin = CGFloat(index) * tileWidth
            let width = min(tileWidth, size.width - origin)
            let rawTime = sourceStart + sourceDuration * Double((origin + width / 2) / size.width)
            let rawTicks = Int64((rawTime * 600).rounded())
            let snappedTicks = Int64((Double(rawTicks) / Double(gridTicks)).rounded()) * gridTicks
            // A single representative frame must not jump to the head or
            // tail of its source as the zoom crosses a sampling threshold.
            let requestedTicks = size.width <= tileWidth ? rawTicks : snappedTicks
            let timeValue = min(max(requestedTicks, firstTimeValue), lastTimeValue)
            let time = Double(timeValue) / 600
            let tolerance = max(min(0.25, sourceDuration * Double(width / size.width) / 3,
                time - sourceStart, sourceStart + sourceDuration - time), 0)
            let toleranceValue = Int64(floor(tolerance * 50)) * 12
            return Tile(index: index, origin: origin, width: width,
                sample: Sample(timeValue: timeValue, toleranceValue: toleranceValue, coverageTicks: coverageTicks))
        }
    }

    private func makeRequest(tiles: [Tile], source: SourceIdentity?) -> Request {
        let priority = priorityRange.map { range in
            tiles.filter { $0.origin + $0.width > range.lowerBound && $0.origin < range.upperBound }
        } ?? tiles
        let priorityIndices = Set(priority.map(\.index))
        let ordered = priority + tiles.filter { !priorityIndices.contains($0.index) }
        var seen: Set<Int64> = []
        let samples = ordered.compactMap { tile in
            seen.insert(tile.sample.timeValue).inserted ? tile.sample : nil
        }
        return Request(source: source,
            sourceStart: sourceStart, sourceDuration: sourceDuration, samples: samples,
            priorityTimes: Set(priority.map { $0.sample.timeValue }),
            isEnabled: isEnabled, isEditorActive: isEditorActive)
    }

    private func load(_ request: Request) async {
        guard request.isEnabled, request.isEditorActive,
              let source = request.source, requestIsCurrent(request),
              !request.samples.isEmpty else { return }
        var decoded = availableFrames(for: source)
        let missingInitial = request.samples.filter { !Self.hasCoveringFrame(for: $0, in: decoded) }
        if missingInitial.isEmpty {
            return
        }
        // Debounce rapid zoom-out/zoom-in sweeps: clips that already display a
        // cached picture wait longer before decoding refinements so fast zooms
        // never choke AVAssetImageGenerator with throwaway intermediate frames.
        let delayMS: Int = if !decoded.isEmpty {
            request.priorityTimes.isEmpty ? 220 : 120
        } else {
            request.priorityTimes.isEmpty ? 160 : 35
        }
        do {
            try await Task.sleep(for: .milliseconds(delayMS))
        } catch { return }
        for attempt in 0..<3 {
            guard requestIsCurrent(request) else { return }
            let shared = mediaSession.filmstripCachedFrames(sourceID: sourceID, sourceStart: sourceStart, sourceDuration: sourceDuration)
            decoded.merge(shared) { existing, _ in existing }
            var unpublishedCount = 0
            var hasPublishedNewFrame = false
            for sample in request.samples where !Self.hasCoveringFrame(for: sample, in: decoded) {
                guard requestIsCurrent(request) else { return }
                if let frame = await mediaSession.filmstripThumbnail(sourceID: sourceID,
                    atSourceTime: Double(sample.timeValue) / 600,
                    tolerance: Double(sample.toleranceValue) / 600
                ) {
                    guard requestIsCurrent(request) else { return }
                    decoded[sample.timeValue] = frame
                    unpublishedCount += 1
                    if !hasPublishedNewFrame || unpublishedCount == 4 {
                        publish(decoded, source: source, request: request)
                        unpublishedCount = 0
                        hasPublishedNewFrame = true
                    }
                }
                await Task.yield()
            }
            guard requestIsCurrent(request) else { return }
            if unpublishedCount > 0 || !hasPublishedNewFrame {
                publish(decoded, source: source, request: request)
            }
            if request.samples.allSatisfy({ Self.hasCoveringFrame(for: $0, in: decoded) }) { return }
            if attempt < 2 {
                do { try await Task.sleep(for: .milliseconds(attempt == 0 ? 300 : 1_200)) }
                catch { return }
            }
        }
        let missing = request.samples.filter { !Self.hasCoveringFrame(for: $0, in: decoded) }.count
        if missing > 0 {
            Self.logger.warning("Filmstrip still missing \(missing) samples after three attempts")
        }
    }

    private func requestIsCurrent(_ request: Request) -> Bool {
        !Task.isCancelled && request.source == sourceIdentity
    }

    private func availableFrames(for source: SourceIdentity?) -> [Int64: CGImage] {
        guard source != nil, source == sourceIdentity else { return [:] }
        return compatibleFrames(for: source).merging(mediaSession.filmstripCachedFrames(sourceID: sourceID,
            sourceStart: sourceStart, sourceDuration: sourceDuration)) { existing, _ in existing }
    }

    private func compatibleFrames(for source: SourceIdentity?) -> [Int64: CGImage] {
        guard source != nil, frameSource == source else { return [:] }
        return frames.filter {
            let time = Double($0.key) / 600
            return time >= sourceStart && time < sourceStart + sourceDuration
        }
    }

    private func nearestFrame(to time: Int64, in images: [Int64: CGImage]) -> CGImage? {
        images[time] ?? images.min {
            let left = abs(Double($0.key) - Double(time))
            let right = abs(Double($1.key) - Double(time))
            return left == right ? $0.key < $1.key : left < right
        }?.value
    }

    private func draw(_ frame: CGImage, tile: Tile, origin: CGFloat,
                      height: CGFloat, context: GraphicsContext) {
        let box = EditorTimelineClipGeometry.filmTile(x: tile.origin - origin, width: tile.width,
                                                      height: height, scale: displayScale)
        let scale = max(box.height / CGFloat(frame.height), box.width / CGFloat(frame.width))
        let size = CGSize(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
        let rect = CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                          width: size.width, height: size.height)
        var layer = context
        layer.clip(to: Path(box), style: FillStyle(antialiased: false))
        layer.draw(Image(decorative: frame, scale: 1), in: rect)
    }

    private func publish(_ decoded: [Int64: CGImage], source: SourceIdentity, request: Request) {
        let requested = Set(request.samples.map(\.timeValue))
        let center = request.samples.isEmpty ? 0 : request.samples.map { Double($0.timeValue) }.reduce(0, +)
            / Double(request.samples.count)
        let limit = min(max(requested.count * 2, 32), 160)
        func rank(_ time: Int64) -> Int {
            request.priorityTimes.contains(time) ? 0 : (requested.contains(time) ? 1 : 2)
        }
        let retained = Dictionary(uniqueKeysWithValues: decoded.keys.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            let left = abs(Double($0) - center), right = abs(Double($1) - center)
            return left == right ? $0 < $1 : left < right
        }.prefix(limit).compactMap { time in decoded[time].map { (time, $0) } })
        if frameSource == source,
           retained.count == frames.count,
           retained.allSatisfy({ frames[$0.key] === $0.value }) { return }
        withTransaction(Transaction(animation: nil)) {
            frames = retained
            frameSource = source
        }
    }
}
