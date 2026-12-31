import AppKit
import Foundation
import Observation
import QuartzCore
import RecorderCore

/// A local NSEvent monitor outlives the SwiftUI value that installed it.
/// Reading the skimming preference through that captured value freezes the
/// switch at its launch state, so keep the live value in a stable reference.
@MainActor
final class EditorTimelineHoverPreviewGate {
    var isEnabled = false
}

@MainActor
protocol EditorTimelineHoverLocationObserver: AnyObject {
    func timelineHoverLocationDidChange()
}

/// Pointer motion is transient presentation data, not a timeline edit. Keep
/// it outside SwiftUI observation so each mouse event only moves the guide.
@MainActor
final class EditorTimelineHoverLocation {
    private(set) var viewportPoint: CGPoint?
    weak var observer: (any EditorTimelineHoverLocationObserver)?

    func update(to point: CGPoint?) {
        guard viewportPoint != point else { return }
        viewportPoint = point
        observer?.timelineHoverLocationDidChange()
    }
}

/// Reorder geometry is a gesture-local preview; the project changes once on
/// drop. Thresholds use the original lane, so moving neighbours cannot move
/// their own hit targets back under the pointer and oscillate the order.
struct PrimarySegmentReorderDraft: Equatable {
    let segmentID: UUID
    let segmentIDs: Set<UUID>
    let originalSegments: [ResolvedRecordingSegment]
    let originalIndex: Int
    // Fixed drag geometry. Only the order changes at a midpoint.
    let movingSegments: [ResolvedRecordingSegment]
    private let stationary: [ResolvedRecordingSegment]
    private let originalSlot: Int
    /// Highlights follow their owner. Positions come from the same remap as the drop.
    let attachedOverlayOwners: [UUID: UUID]
    private(set) var destination: Int
    private(set) var segments: [ResolvedRecordingSegment]

    init?(
        segmentID: UUID,
        selectedIDs: Set<UUID> = [],
        segments: [ResolvedRecordingSegment],
        overlayRanges: [(id: UUID, start: TimeInterval, end: TimeInterval)] = []
    ) {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return nil }
        self.segmentID = segmentID
        let movingIDs: Set<UUID> = selectedIDs.contains(segmentID) ? selectedIDs.intersection(segments.map(\.id)) : [segmentID]
        segmentIDs = movingIDs
        originalSegments = segments
        originalIndex = index
        movingSegments = segments.filter { movingIDs.contains($0.id) }
        stationary = segments.filter { !movingIDs.contains($0.id) }
        originalSlot = segments.prefix { !movingIDs.contains($0.id) }.count
        destination = originalSlot
        self.segments = segments
        var owners: [UUID: UUID] = [:]
        for item in overlayRanges {
            guard let i = ProjectTimelineEditing.maximumOverlapIndex(in: segments, start: item.start, end: item.end),
                  movingIDs.contains(segments[i].id) else { continue }
            owners[item.id] = segments[i].id
        }
        attachedOverlayOwners = owners
    }

    var original: ResolvedRecordingSegment { originalSegments[originalIndex] }
    var insertionTime: TimeInterval { segments[destination].outputStart }

    /// The insertion slot can jump at a neighbour's midpoint. Compensate
    /// for that jump so the exact spot pressed stays under the pointer,
    /// including when a disjoint selection becomes a contiguous group.
    var floatingOffset: TimeInterval {
        guard let grabbed = segments.first(where: { $0.id == segmentID }) else { return 0 }
        return original.outputStart - grabbed.outputStart
    }

    /// Stationary clips keep their source pixels in the pre-drag envelope.
    /// Moving a single item only shifts the intervening range by its length.
    func waveformSourceOffset(at index: Int) -> TimeInterval {
        guard segmentIDs.count == 1 else { return 0 }
        if index >= originalIndex && index < destination { return original.outputDuration }
        if index <= originalIndex && index > destination { return -original.outputDuration }
        return 0
    }

    var movingDuration: TimeInterval {
        movingSegments.reduce(0) { $0 + $1.outputDuration }
    }

    @discardableResult
    mutating func update(translation: TimeInterval) -> Bool {
        guard translation.isFinite,
              let leading = movingSegments.first,
              let trailing = movingSegments.last else { return false }
        // Use the moving block's leading edge when dragging left and trailing
        // edge when dragging right against fixed pre-drag midpoints. A long
        // clip crossing a short clip swaps as soon as its leading edge passes
        // halfway through the short clip, with zero oscillation.
        let edge = (translation < 0 ? leading.outputStart : trailing.outputEnd) + translation
        var next = translation < 0 ? 0 : originalSlot
        var high = translation > 0 ? stationary.count : originalSlot
        while next < high {
            let mid = (next + high) / 2
            let segment = stationary[mid]
            if segment.outputStart + segment.outputDuration / 2 < edge { next = mid + 1 }
            else { high = mid }
        }
        // Noncontiguous selections can become a block even in their initial slot.
        guard next != destination || !segments[next..<(next + movingSegments.count)]
            .allSatisfy({ segmentIDs.contains($0.id) }) else { return false }
        destination = next
        var order = stationary
        order.insert(contentsOf: movingSegments, at: next)
        var start: TimeInterval = 0
        segments = order.map { segment in
            let placed = ResolvedRecordingSegment(id: segment.id,
                sourceStart: segment.sourceStart, sourceDuration: segment.sourceDuration,
                playbackRate: segment.playbackRate, outputStart: start, media: segment.media,
                sourceID: segment.sourceID, sceneStyle: segment.sceneStyle,
                crop: segment.crop, mediaRotation: segment.mediaRotation)
            start += placed.outputDuration
            return placed
        }
        return true
    }
}

/// A press is classified once using the actual clip rectangle, before any
/// trimming/ripple/reorder changes its position. A seam click and an edge drag
/// share this session rather than competing hit-test layers.
struct PrimarySegmentPointerSession {
    let id = UUID()
    /// A nil cell owns the shared hit surface of a dense overview.
    let cellID: UUID?
    let pressedID: UUID
    let segment: ResolvedRecordingSegment
    let edge: RecordingSegmentTrimEdge?
    let modifiers: NSEvent.ModifierFlags
    let junction: EditorTimelineSegmentJunction?
    let laneWidth: CGFloat
    let duration: TimeInterval
    var startX: CGFloat = 0
    var isDragging = false
}

struct PrimarySegmentTrimDraft: Equatable {
    let segmentID: UUID
    let edge: RecordingSegmentTrimEdge
    let original: ResolvedRecordingSegment
    /// Stable restoration limits captured once when the pointer gesture starts.
    /// They do not change while the draft moves, so the hot path must not scan
    /// the entire project again for every mouse event.
    let minimumOutputTime: TimeInterval
    let maximumOutputTime: TimeInterval
    var proposedOutputTime: TimeInterval

    init(
        segmentID: UUID,
        edge: RecordingSegmentTrimEdge,
        original: ResolvedRecordingSegment,
        minimumOutputTime: TimeInterval? = nil,
        maximumOutputTime: TimeInterval? = nil,
        proposedOutputTime: TimeInterval
    ) {
        self.segmentID = segmentID
        self.edge = edge
        self.original = original
        self.minimumOutputTime = minimumOutputTime ?? original.outputStart
        self.maximumOutputTime = maximumOutputTime ?? original.outputEnd
        self.proposedOutputTime = proposedOutputTime
    }
}

struct PrimarySegmentRetimeDraft: Equatable {
    let segmentID: UUID
    let original: ResolvedRecordingSegment
    var proposedRate: Double
}

/// Keep the opposite edge stationary while the handle follows the pointer.
/// Dragging the left edge uses a temporary origin. On release the committed
/// sequence is anchored at zero again.
struct PrimaryEdgePreview: Equatable {
    let original: ResolvedRecordingSegment
    let edge: RecordingSegmentTrimEdge
    let start: TimeInterval
    var neighborShift: TimeInterval {
        edge == .left ? start - original.outputStart : local.outputDuration - original.outputDuration
    }
    /// A one-clip plan starts at zero. This keeps audio sample and gain times
    /// aligned even when editing the middle of a long sequence.
    let local: ResolvedRecordingSegment

    init(_ original: ResolvedRecordingSegment, edge: RecordingSegmentTrimEdge,
         time: TimeInterval, retime: Double? = nil) {
        self.original = original
        self.edge = edge
        start = edge == .left ? time : original.outputStart
        let end = edge == .right ? time : original.outputEnd
        let sourceStart = original.sourceStart + (start - original.outputStart) * original.playbackRate
        let sourceDuration = retime == nil ? (end - start) * original.playbackRate : original.sourceDuration
        local = ResolvedRecordingSegment(
            id: original.id, sourceStart: max(0, sourceStart), sourceDuration: max(0, sourceDuration),
            playbackRate: retime ?? original.playbackRate, outputStart: 0,
            media: original.media, sourceID: original.sourceID, sceneStyle: original.sceneStyle,
            crop: original.crop, mediaRotation: original.mediaRotation
        )
    }
}

/// Partition the visible row once at pickup. Moving the handle only translates
/// the neighbour group. The pressed view, document clock and hit map stay put.
struct PrimaryRipple: Equatable {
    let index: Int
    let edge: RecordingSegmentTrimEdge

    init?(index: Int?, intent: EditorTimelineGestureIntent?) {
        guard let index else { return nil }
        self.index = index
        switch intent {
        case .primaryTrim(_, let edge): self.edge = edge
        case .primaryRetime: self.edge = .right
        default: return nil
        }
    }

    func moves(_ other: Int) -> Bool {
        edge == .left ? other < index : other > index
    }

    /// Shortening can bring previously offscreen cuts into the viewport.
    /// Buffer at most one extra viewport on the pulled side, even at 4096×.
    func samplingRange(_ visible: ClosedRange<CGFloat>, width: CGFloat) -> ClosedRange<CGFloat> {
        let span = visible.upperBound - visible.lowerBound
        guard span > 1 else { return visible }
        return edge == .left
            ? max(0, visible.lowerBound - span)...visible.upperBound
            : visible.lowerBound...max(visible.lowerBound, min(width, visible.upperBound + span))
    }
}

struct EditorTimelineSegmentJunction: Equatable, Identifiable {
    let previousSegmentID: UUID
    let nextSegmentID: UUID
    let outputTime: TimeInterval
    let removedDuration: TimeInterval

    /// A junction survives layout/ripple changes as long as its right-hand
    /// retained segment survives.
    var id: UUID { nextSegmentID }

    var hasRemovedSourceGap: Bool {
        removedDuration > 1.0 / 120_000.0
    }
}

struct EditorTimelineLeadingGap: Equatable, Identifiable {
    let nextSegmentID: UUID
    let removedDuration: TimeInterval

    var id: UUID { nextSegmentID }
}

struct EditorTimelineTrailingGap: Equatable, Identifiable {
    let previousSegmentID: UUID
    let outputTime: TimeInterval
    let removedDuration: TimeInterval

    var id: UUID { previousSegmentID }
}

/// Pure presentation decisions for the primary-recording lane. Keeping this
/// separate from SwiftUI makes ripple layout, trim previews, and pointer-clock
/// conversion testable without launching an editor window.
enum EditorPrimaryTimelinePresentation {
    static func leadingGap(from map: TimelineMap) -> EditorTimelineLeadingGap? {
        guard let first = map.segments.first, first.media == nil,
              first.sourceStart > 1.0 / 120_000.0 else { return nil }
        return EditorTimelineLeadingGap(
            nextSegmentID: first.id,
            removedDuration: first.sourceStart
        )
    }

    static func trailingGap(from map: TimelineMap) -> EditorTimelineTrailingGap? {
        guard let last = map.segments.last, last.media == nil else { return nil }
        let removedDuration = (map.sourceDurations[last.sourceID] ?? 0) - last.sourceEnd
        guard removedDuration > 1.0 / 120_000.0 else { return nil }
        return EditorTimelineTrailingGap(
            previousSegmentID: last.id,
            outputTime: map.outputDuration,
            removedDuration: removedDuration
        )
    }

    static func segmentJunctions(
        from map: TimelineMap, audio: [UUID: PrimarySegmentAudioOverrides]
    ) -> [EditorTimelineSegmentJunction] {
        map.segments.indices.dropFirst().compactMap { junction(before: $0, in: map, audio: audio) }
    }

    /// A hole between recordings of the same source can be restored even
    /// when either neighbour has since been graded, cropped or retimed.
    static func junction(
        before index: Int, in map: TimelineMap, audio: [UUID: PrimarySegmentAudioOverrides] = [:]
    ) -> EditorTimelineSegmentJunction? {
        guard index > 0, index < map.segments.count else { return nil }
        let previous = map.segments[index - 1], next = map.segments[index]
        let gap = next.sourceStart - previous.sourceEnd
        let restores = gap > 1.0 / 120_000.0 && previous.media == nil && next.media == nil
            && previous.sourceID == next.sourceID
        guard restores || ProjectTimelineEditing.primaryMergeIssue(previous, next, audio: audio) == nil else {
            return nil
        }
        return EditorTimelineSegmentJunction(
            previousSegmentID: previous.id,
            nextSegmentID: next.id,
            outputTime: previous.outputEnd,
            removedDuration: restores ? gap : 0
        )
    }

    static func timelineMap(
        sourceDurations: [UUID: TimeInterval],
        project: RecorderProject
    ) throws -> TimelineMap {
        try TimelineMap(
            sourceSequence: project.timeline.sourceSequence,
            sourceDurations: sourceDurations
        )
    }

    static func displaySegments(
        from map: TimelineMap,
        trimDraft: PrimarySegmentTrimDraft?,
        retimeDraft: PrimarySegmentRetimeDraft?
    ) -> [ResolvedRecordingSegment] {
        let hasTrimDraft = trimDraft.map { draft in
            map.segments.contains(where: { $0.id == draft.segmentID })
        } ?? false
        let hasRetimeDraft = retimeDraft.map { draft in
            map.segments.contains(where: { $0.id == draft.segmentID })
        } ?? false
        guard hasTrimDraft || hasRetimeDraft else { return map.segments }

        var outputStart: TimeInterval = 0
        return map.segments.map { segment in
            var sourceStart = segment.sourceStart
            var sourceDuration = segment.sourceDuration
            var playbackRate = segment.playbackRate
            if let trimDraft, segment.id == trimDraft.segmentID {
                switch trimDraft.edge {
                case .left:
                    let removedOutputDuration = trimDraft.proposedOutputTime
                        - segment.outputStart
                    let removedSourceDuration = removedOutputDuration
                        * segment.playbackRate
                    sourceStart += removedSourceDuration
                    sourceDuration -= removedSourceDuration
                    // Ripple trim keeps the authored edit point contiguous:
                    // the trimmed clip starts where the preceding clip ends,
                    // and every following clip shifts by the removed/inserted
                    // duration. The hover guide still follows the pointer, so
                    // the draft can match the exact post-commit geometry
                    // without jumping left on mouse-up.
                case .right:
                    sourceDuration = (trimDraft.proposedOutputTime - segment.outputStart)
                        * segment.playbackRate
                }
            }
            if let retimeDraft, segment.id == retimeDraft.segmentID {
                playbackRate = min(
                    max(
                        retimeDraft.proposedRate,
                        RecordingSegment.minimumPlaybackRate
                    ),
                    RecordingSegment.maximumPlaybackRate
                )
            }
            let displayed = ResolvedRecordingSegment(
                id: segment.id,
                sourceStart: sourceStart,
                sourceDuration: max(sourceDuration, 0),
                playbackRate: playbackRate,
                outputStart: outputStart,
                media: segment.media,
                sourceID: segment.sourceID, sceneStyle: segment.sceneStyle,
                crop: segment.crop, mediaRotation: segment.mediaRotation
            )
            outputStart += displayed.outputDuration
            return displayed
        }
    }

    /// Capture the source material available immediately before and after one
    /// authored segment. This is intentionally paid once at gesture start;
    /// subsequent pointer updates reuse the limits stored in the draft.
    static func trimDraftOrigin(
        segmentID: UUID,
        edge: RecordingSegmentTrimEdge,
        map: TimelineMap,
        sourceDurations: [UUID: TimeInterval],
        minimumSegmentDuration: TimeInterval
    ) -> PrimarySegmentTrimDraft? {
        guard let segment = map.segments.first(where: { $0.id == segmentID }) else {
            return nil
        }
        let previousSourceEnd: TimeInterval = 0
        let nextSourceStart = segment.media?.editableDuration ?? sourceDurations[segment.sourceID] ?? 0
        // A nearby magnet can be the opposite edge of a tiny clip. Keep the
        // same legal interval through pointer, frame and magnetic alignment.
        let removable = max(0, segment.outputDuration - max(minimumSegmentDuration, 0.000_001))
        let minimumOutputTime = edge == .left
            ? segment.outputStart - max(segment.sourceStart - previousSourceEnd, 0) / segment.playbackRate
            : segment.outputEnd - removable
        let maximumOutputTime = edge == .right
            ? segment.outputEnd + max(nextSourceStart - segment.sourceEnd, 0) / segment.playbackRate
            : segment.outputStart + removable
        return PrimarySegmentTrimDraft(
            segmentID: segmentID,
            edge: edge,
            original: segment,
            minimumOutputTime: minimumOutputTime,
            maximumOutputTime: maximumOutputTime,
            proposedOutputTime: edge == .left ? segment.outputStart : segment.outputEnd
        )
    }

    /// Keep hover and Option-click on the same output-time anchor. Rounding
    /// through screen pixels or the frame grid can move a fractional cut.
    static func cutAnchor(
        pointerX: CGFloat, width: CGFloat, duration: TimeInterval,
        segments: [ResolvedRecordingSegment], playbackTime: TimeInterval,
        markerPoints: [TimeInterval], tolerance: CGFloat = 7
    ) -> TimeInterval? {
        guard pointerX.isFinite, width.isFinite, width > 0,
              duration.isFinite, duration > 0 else { return nil }
        let time = pointerX / width * duration
        let radius = max(tolerance.isFinite ? tolerance : 0, 0) / width * duration
        var nearest: Double?
        func consider(_ candidate: Double) {
            let distance = abs(candidate - time)
            if distance <= radius, distance < (nearest.map { abs($0 - time) } ?? .infinity) {
                nearest = candidate
            }
        }
        var lower = segments.startIndex, upper = segments.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if segments[middle].outputStart < time { lower = middle + 1 }
            else { upper = middle }
        }
        if lower > segments.startIndex { consider(segments[lower - 1].outputStart) }
        if lower < segments.endIndex { consider(segments[lower].outputStart) }
        else if let end = segments.last?.outputEnd { consider(end) }
        for point in markerPoints { consider(point) }
        consider(playbackTime)
        return nearest
    }

    static func trimOutputTime(
        for segment: ResolvedRecordingSegment,
        edge: RecordingSegmentTrimEdge,
        translation: CGFloat,
        laneWidth: CGFloat,
        outputDuration: TimeInterval,
        minimumSegmentDuration: TimeInterval,
        minimumOutputTime: TimeInterval? = nil,
        maximumOutputTime: TimeInterval? = nil
    ) -> TimeInterval {
        guard laneWidth.isFinite, laneWidth > 0,
              outputDuration.isFinite, outputDuration > 0 else {
            return edge == .left ? segment.outputStart : segment.outputEnd
        }
        let delta = TimeInterval(translation / laneWidth) * outputDuration
        let retainedDuration = min(
            max(minimumSegmentDuration, 0.000_001),
            segment.outputDuration
        )
        switch edge {
        case .left:
            let lower = min(minimumOutputTime ?? segment.outputStart, segment.outputStart)
            return min(
                max(segment.outputStart + delta, lower),
                segment.outputEnd - retainedDuration
            )
        case .right:
            let upper = max(maximumOutputTime ?? segment.outputEnd, segment.outputEnd)
            return max(
                min(segment.outputEnd + delta, upper),
                segment.outputStart + retainedDuration
            )
        }
    }

    /// Keep pointer-drag preview on the already-installed composition. The
    /// leading edge shows the first retained frame; the trailing edge shows
    /// the final retained frame. Restoring material outside the current media
    /// plan stays on its nearest existing boundary until the one final commit
    /// installs the expanded plan.
    static func trimPreviewTime(
        for draft: PrimarySegmentTrimDraft,
        frameDuration: TimeInterval
    ) -> TimeInterval {
        let original = draft.original
        let frame = max(
            frameDuration.isFinite ? frameDuration : 0,
            1.0 / 120_000.0
        )
        let lastVisibleFrame = max(
            original.outputEnd - frame,
            original.outputStart
        )
        switch draft.edge {
        case .left:
            return min(
                max(draft.proposedOutputTime, original.outputStart),
                lastVisibleFrame
            )
        case .right:
            return min(
                max(draft.proposedOutputTime - frame, original.outputStart),
                lastVisibleFrame
            )
        }
    }


}

/// Immutable time anchor used while SwiftUI changes the document width. A
/// burst of wheel events may arrive before NSScrollView has laid out even the
/// first new width, so the semantic time under the pointer—not a stale pixel
/// offset—must survive across the whole burst.
enum EditorTimelineGeometry {
    /// Generous hit zone at the right edge of the timeline so dropping media
    /// near the end always snaps cleanly to `duration` and triggers the
    /// smooth auto-make-room ("往前让") append preview.
    static let endAppendHitZoneWidth: CGFloat = 44

    static func endAppendReserveWidth(for laneWidth: CGFloat) -> CGFloat {
        min(max(laneWidth * 0.14, 104), 148)
    }
}

struct EditorTimelineZoomAnchor: Equatable {
    let contentFraction: CGFloat
    let viewportX: CGFloat
    let targetContentWidth: CGFloat

    init(
        pointerViewportX: CGFloat,
        contentOffsetX: CGFloat,
        contentWidth: CGFloat,
        targetContentWidth: CGFloat
    ) {
        let safeWidth = max(contentWidth, 1)
        contentFraction = min(
            max((contentOffsetX + pointerViewportX) / safeWidth, 0),
            1
        )
        viewportX = max(pointerViewportX, 0)
        self.targetContentWidth = max(targetContentWidth, 1)
    }

    func scrollOffset(viewportWidth: CGFloat, trailingPadding: CGFloat = 0) -> CGFloat {
        let maximumOffset = max(targetContentWidth + max(trailingPadding, 0) - max(viewportWidth, 0), 0)
        return min(
            max(contentFraction * targetContentWidth - viewportX, 0),
            maximumOffset
        )
    }
}

/// A trackpad can deliver several wheel/magnify events inside one display
/// frame. Applying every event immediately makes SwiftUI rebuild the complete
/// timeline and resizes NSScrollView several times before any of those frames
/// can be shown. Keep the exact accumulated zoom target, but publish at most
/// once per display frame.
enum EditorTimelineZoomPolicy {
    static let minimum = 1.0
    /// A fixed 480× ceiling still compressed a 30-minute, 60 fps recording to
    /// roughly seven points per frame on a laptop viewport. The timeline is
    /// viewport-virtualized, so the document may safely become wide enough for
    /// frame-accurate edge work without materializing the complete waveform.
    static let maximum = 4_096.0

    static func clamped(_ value: Double) -> Double {
        min(max(value.isFinite ? value : minimum, minimum), maximum)
    }
}

@MainActor
final class EditorTimelineZoomInputCoalescer: NSObject {
    typealias Apply = @MainActor (_ targetZoom: Double, _ pointerViewportX: CGFloat?) -> Void

    private var pendingTargetZoom: Double?
    private var latestPointerViewportX: CGFloat?
    private var pendingApply: Apply?
    private var displayLink: CADisplayLink?
    private weak var linkedScreen: NSScreen?
    private var fallbackIsScheduled = false

    func enqueue(
        currentZoom: Double,
        deltaY: CGFloat,
        pointerViewportX: CGFloat?,
        apply: @escaping Apply
    ) {
        enqueue(currentZoom: currentZoom, scaleBy: pow(1.24, Double(deltaY)),
                pointerViewportX: pointerViewportX, apply: apply)
    }

    func enqueue(
        currentZoom: Double,
        scaleBy factor: Double,
        pointerViewportX: CGFloat?,
        apply: @escaping Apply
    ) {
        enqueue(targetZoom: (pendingTargetZoom ?? currentZoom) * factor,
                pointerViewportX: pointerViewportX, apply: apply)
    }

    /// Keep just the last absolute target and anchor for the next display tick.
    func enqueue(
        targetZoom: Double,
        pointerViewportX: CGFloat?,
        apply: @escaping Apply
    ) {
        pendingTargetZoom = EditorTimelineZoomPolicy.clamped(targetZoom)
        latestPointerViewportX = pointerViewportX
        pendingApply = apply
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !fallbackIsScheduled else { return }
        let window = NSApp?.keyWindow ?? NSApp?.mainWindow
        guard let (screen, maximumRate) = EditorInputDisplayCache.shared.resolve(for: window) else {
            fallbackIsScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.fallbackIsScheduled else { return }
                self.flush()
            }
            return
        }
        let rate = Float(maximumRate)
        if let displayLink, linkedScreen === screen, displayLink.preferredFrameRateRange.preferred == rate {
            displayLink.isPaused = false
            return
        }
        displayLink?.invalidate()
        // A timer interval is not a display frame: an immediate wheel update
        // followed by a sleeping task can both invalidate layout before the
        // same refresh. Share one common-mode display callback for the burst,
        // leaving the preview's frame callback time to run between layouts.
        let link = screen.displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        displayLink = link
        linkedScreen = screen
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        flush()
    }

    func flush() {
        // Reuse the native link during a continuous gesture; do not allocate
        // and tear down a display source for every single zoom frame.
        displayLink?.isPaused = true
        fallbackIsScheduled = false
        let targetZoom = pendingTargetZoom
        let pointerViewportX = latestPointerViewportX
        let apply = pendingApply
        pendingTargetZoom = nil
        latestPointerViewportX = nil
        pendingApply = nil
        if let targetZoom, let apply {
            apply(targetZoom, pointerViewportX)
        }
    }

    func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        linkedScreen = nil
        fallbackIsScheduled = false
        pendingTargetZoom = nil
        latestPointerViewportX = nil
        pendingApply = nil
    }
}

enum EditorMotionTimelineTrack: Equatable {
    case screen
    case camera
}

enum EditorMotionTimelineEditMode: Equatable {
    case move
    case leading
    case trailing

    func movingEdges(start: TimeInterval, end: TimeInterval, followingEndOffsets: [TimeInterval] = []) -> [TimeInterval] {
        switch self {
        case .move: [start, end]
        case .leading: [start]
        case .trailing: [end] + followingEndOffsets.map { end + $0 }
        }
    }
}

struct EditorMotionTimelineClip: Equatable, Identifiable {
    let id: UUID
    let timing: TransitionTiming
    let track: EditorMotionTimelineTrack
    /// 跨轨道配对 ID（组合布局预设成对插入）；拖动/缩放时同组片段跟随。
    var groupID: UUID? = nil
    var cameraTarget: CameraMotionState?

    func trackLabel(index: Int) -> String {
        guard track == .camera, let cameraTarget else {
            return String(format: appLocalized(track == .screen ? "3D %lld" : "运镜 %lld"), Int64(index + 1))
        }
        let position: String
        if cameraTarget.opacity <= 0 {
            position = "隐藏"
        } else if cameraTarget.layout == .fullscreen {
            position = "全屏"
        } else {
            func third(_ v: Double) -> Int { v < 1.0 / 3 ? -1 : v > 2.0 / 3 ? 1 : 0 }
            position = switch (third(cameraTarget.position.x), third(cameraTarget.position.y)) {
            case (-1, -1): "左上"
            case (0, -1): "上方"
            case (1, -1): "右上"
            case (-1, 0): "左侧"
            case (1, 0): "右侧"
            case (-1, 1): "左下"
            case (0, 1): "下方"
            case (1, 1): "右下"
            default: "居中"
            }
        }
        return String(format: appLocalized("镜头 · %@"), appLocalized(position))
    }
}

struct EditorMotionTimelineBounds: Equatable {
    let previousEnd: TimeInterval
    let previousClear: TimeInterval
    let nextStart: TimeInterval
}

struct EditorMotionTimelineGestureOrigin: Equatable {
    let clip: EditorMotionTimelineClip
    let mode: EditorMotionTimelineEditMode
    let bounds: EditorMotionTimelineBounds
    /// 拖动开始时同组配对片段的持久态快照；联动跟随必须从这里计算，
    /// 否则每一帧都会在伙伴已移动的位置上再次叠加总位移（越拖越乱）。
    var partnerOrigins: [EditorMotionPartnerOrigin] = []
}

struct EditorMotionPartnerOrigin: Equatable {
    let id: UUID
    let timing: TransitionTiming
}

enum EditorOverlayTimelineKind: Equatable {
    case screenEffect
    case mosaic
    case sticker
    case animation
    case audio
    case subtitle
    case video

    /// Tells the overlay lane's clip kinds apart at a glance.
    var symbol: String {
        switch self {
        case .screenEffect: "camera.filters"
        case .mosaic: "circle.dotted"
        case .sticker: "photo"
        case .animation: "sparkles"
        case .audio: "music.note"
        case .subtitle: "captions.bubble"
        case .video: "film"
        }
    }

    func selection(id: UUID) -> EditorSelection {
        switch self {
        case .screenEffect: return .screenEffect(id)
        case .mosaic: return .mosaic(id)
        case .sticker: return .sticker(id)
        case .animation: return .animation(id)
        case .audio: return .audioClip(id)
        case .subtitle: return .subtitle(id)
        case .video: return .videoClip(id)
        }
    }

    var moveActionName: String {
        switch self {
        case .screenEffect: return "移动画面效果"
        case .mosaic: return "移动打码"
        case .sticker: return "移动贴图"
        case .animation: return "移动动效"
        case .audio: return "移动音频"
        case .subtitle: return "移动字幕"
        case .video: return "移动视频"
        }
    }

    var resizeActionName: String {
        switch self {
        case .screenEffect: return "调整画面效果时长"
        case .mosaic: return "调整打码时长"
        case .sticker: return "调整贴图时长"
        case .animation: return "调整动效时长"
        case .audio: return "调整音频时长"
        case .subtitle: return "调整字幕时长"
        case .video: return "调整视频时长"
        }
    }
}

struct EditorOverlayPointerPress {
    let id = UUID()
    let selection: EditorSelection?
    let modifiers: NSEvent.ModifierFlags
    var didDrag = false
    var grip: TimelineOverlayClip? = nil
}

struct EditorOverlayTimelineDrag: Equatable {
    let kind: EditorOverlayTimelineKind
    let id: UUID
    let mode: EditorMotionTimelineEditMode
    let original: OverlayTiming
    var sourceStart: TimeInterval = 0
    var playbackRate: Double = 1

    var sourceFileEnd: TimeInterval?
    var stickerLoopDuration: TimeInterval?
    var isTitleScene = false
    var isFreezeFrame = false
    var subtitleConstraints: EditorSubtitleDragConstraints?
    private(set) var rippleFollowerIDs: Set<UUID> = []
    private(set) var followingEndOffsets: [TimeInterval] = []

    /// Capture the original lane once. All later visuals ripple, but only the
    /// far edge of a clip touching the hold is a handle for this resize.
    mutating func captureFreezeFollowers(on layer: Int, clips: [TimelineOverlayClip]) {
        guard isFreezeFrame, mode == .trailing else { return }
        for clip in clips where clip.layer == layer && clip.timing.startTime >= original.endTime - 1e-9
            && (clip.kind == .video || clip.kind == .sticker || clip.kind == .animation) {
            rippleFollowerIDs.insert(clip.id)
            if abs(clip.timing.startTime - original.endTime) <= 1e-9 {
                followingEndOffsets.append(clip.timing.endTime - original.endTime)
            }
        }
    }

    var maximumTrailingEndTime: TimeInterval {
        guard kind == .video, !isFreezeFrame else { return .infinity }
        guard let sourceFileEnd else { return original.endTime }
        return original.startTime + (sourceFileEnd - sourceStart) / playbackRate
    }

    var minimumLeadingStartTime: TimeInterval {
        switch kind {
        case .animation where isTitleScene: 0
        case .animation, .audio, .video: max(0, original.startTime - sourceStart / max(playbackRate, 0.001))
        // A still image can cover any interval. An animated GIF repeats.
        default: 0
        }
    }

    func leadingSourceStart(at start: TimeInterval) -> TimeInterval {
        let offset = sourceStart + (start - original.startTime) * playbackRate
        // When revealing an earlier loop, keep the existing frames at their
        // original timeline positions, even after a split or speed change.
        guard offset < 0, let period = stickerLoopDuration, period > 0 else { return max(0, offset) }
        let phase = offset.truncatingRemainder(dividingBy: period)
        return phase < 0 ? period + phase : 0
    }
}

/// Selection-only timeline policy. Segment identity is derived from the
/// persisted source sequence, so it never depends on an asynchronously rebuilt
/// media plan.
enum EditorTimelineSelectionPresentation {
    static func primarySegmentID(from selection: EditorSelection?) -> UUID? {
        guard case let .primarySegment(id) = selection else { return nil }
        return id
    }

    static func primarySegmentIDs(in sourceSequence: SourceSequence) -> [UUID] {
        switch sourceSequence {
        case .fullRecording:
            return [TimelineMap.fullRecordingSegmentID]
        case let .edited(segments):
            return segments.map(\.id)
        }
    }

    static func reconcilingSelection(
        _ selection: EditorSelection?,
        in timeline: ProjectTimeline
    ) -> EditorSelection? {
        // Resolve by identity, never by time or row index. After a delete a
        // different cue may already occupy exactly the same spot.
        switch selection {
        case let .primarySegment(id):
            return primarySegmentIDs(in: timeline.sourceSequence).contains(id) ? selection : .canvas
        case let .screenMotion(id):
            return timeline.screenMotionClips.contains { $0.id == id } ? selection : .screenMotionTrack
        case let .cameraMotion(id):
            return timeline.cameraMotionClips.contains { $0.id == id } ? selection : .camera
        case let .zoom(id):
            return timeline.zoomClips.contains { $0.id == id } ? selection : .zoomTrack
        case let .screenEffect(id):
            return timeline.screenEffectClips.contains { $0.id == id } ? selection : .canvas
        case let .mosaic(id):
            return timeline.mosaicClips.contains { $0.id == id } ? selection : .canvas
        case let .sticker(id):
            return timeline.stickerClips.contains { $0.id == id } ? selection : .canvas
        case let .animation(id):
            return timeline.animationClips.contains { $0.id == id } ? selection : .canvas
        case let .audioClip(id):
            return timeline.audioClips.contains { $0.id == id } ? selection : .canvas
        case let .subtitle(id):
            return timeline.subtitleCues.contains { $0.id == id } ? selection : .canvas
        case let .videoClip(id):
            return timeline.videoClips.contains { $0.id == id } ? selection : .canvas
        default:
            return selection
        }
    }
}

enum EditorTimelineDeleteTarget: Equatable {
    case primarySegment(UUID)
    case screenMotion(UUID)
    case cameraMotion(UUID)
    case zoom(UUID)
    case screenEffect(UUID)
    case mosaic(UUID)
    case sticker(UUID)
    case animation(UUID)
    case audioClip(UUID)
    case subtitle(UUID)
    case videoClip(UUID)

    init?(selection: EditorSelection?) {
        switch selection {
        case let .primarySegment(id): self = .primarySegment(id)
        case let .screenMotion(id): self = .screenMotion(id)
        case let .cameraMotion(id): self = .cameraMotion(id)
        case let .zoom(id): self = .zoom(id)
        case let .screenEffect(id): self = .screenEffect(id)
        case let .mosaic(id): self = .mosaic(id)
        case let .sticker(id): self = .sticker(id)
        case let .animation(id): self = .animation(id)
        case let .audioClip(id): self = .audioClip(id)
        case let .subtitle(id): self = .subtitle(id)
        case let .videoClip(id): self = .videoClip(id)
        // Keep this exhaustive so adding a new selection requires a decision
        // about deletion, clipboard operations and multi-selection.
        case nil, .canvas, .screen, .keyboard, .crop, .zoomTrack, .screenMotionTrack, .cursor, .camera, .audio:
            return nil
        }
    }
}

/// `S` follows the same precise selection model as deletion. A selected
/// authored effect is split at the playhead; selections that do not represent
/// a timed effect fall back to splitting the primary recording lane.
enum EditorTimelineSplitTarget: Equatable {
    case zoom(UUID)
    case screenMotion(UUID)
    case cameraMotion(UUID)
    case screenEffect(UUID)
    case mosaic(UUID)
    case sticker(UUID)
    case animation(UUID)
    case audioClip(UUID)
    case subtitle(UUID)
    case videoClip(UUID)

    init?(selection: EditorSelection?) {
        switch EditorTimelineDeleteTarget(selection: selection) {
        case let .zoom(id): self = .zoom(id)
        case let .screenMotion(id): self = .screenMotion(id)
        case let .cameraMotion(id): self = .cameraMotion(id)
        case let .screenEffect(id): self = .screenEffect(id)
        case let .mosaic(id): self = .mosaic(id)
        case let .sticker(id): self = .sticker(id)
        case let .animation(id): self = .animation(id)
        case let .audioClip(id): self = .audioClip(id)
        case let .subtitle(id): self = .subtitle(id)
        case let .videoClip(id): self = .videoClip(id)
        case nil, .primarySegment: return nil
        }
    }
}

/// A temporal selection must remain inspectable on the monitor. Selecting a
/// clip while the playhead is already inside it preserves the user's frame;
/// selecting one elsewhere reveals the first useful authored state instead of
/// leaving a selected inspector attached to an invisible object.
enum EditorTimelineSelectionReveal {
    static func time(
        for selection: EditorSelection,
        in project: RecorderProject,
        currentTime: TimeInterval,
        outputDuration: TimeInterval? = nil
    ) -> TimeInterval? {
        let interval: (start: TimeInterval, end: TimeInterval, preferred: TimeInterval)?
        switch selection {
        case let .zoom(id):
            guard let zoom = project.zoomAnimations.first(where: { $0.id == id }) else { return nil }
            let visibleZooms = ZoomAnimationTrack(project.zoomAnimations, outputDuration: outputDuration)
                .forTarget(zoom.target).animations
            interval = visibleZooms.first(where: { $0.id == id }).map {
                (
                    start: $0.startTime,
                    end: min($0.effectEndTime, outputDuration ?? $0.effectEndTime),
                    preferred: $0.startTime + min($0.enterDuration, $0.endTime - $0.startTime)
                )
            }
        case let .screenMotion(id):
            interval = project.timeline.screenMotionClips.first(where: { $0.id == id }).map {
                (start: $0.timing.startTime,
                 end: $0.timing.endTime,
                 preferred: $0.timing.leadInEndTime)
            }
        case let .cameraMotion(id):
            interval = project.timeline.cameraMotionClips.first(where: { $0.id == id }).map {
                (start: $0.timing.startTime,
                 end: $0.timing.endTime,
                 preferred: $0.timing.leadInEndTime)
            }
        case let .screenEffect(id):
            interval = project.timeline.screenEffectClips.first(where: { $0.id == id }).map {
                (start: $0.timing.startTime, end: $0.timing.endTime,
                 preferred: $0.timing.startTime + min(0.2, $0.timing.duration / 2))
            }
        case let .mosaic(id):
            interval = project.timeline.mosaicClips.first(where: { $0.id == id }).map {
                (start: $0.timing.startTime,
                 end: $0.timing.endTime,
                 preferred: $0.timing.startTime)
            }
        case let .sticker(id):
            interval = project.timeline.stickerClips.first(where: { $0.id == id }).map {
                (start: $0.timing.startTime,
                 end: $0.timing.endTime,
                 preferred: $0.timing.startTime)
            }
        default:
            interval = nil
        }
        guard let interval else { return nil }
        let start = max(interval.start, 0)
        let end = max(interval.end, start)
        if currentTime >= start, currentTime < end { return nil }
        guard end > start else { return start }
        return min(max(interval.preferred, start), end - 0.001)
    }
}

/// Locks one mouse-down to one semantic target until mouse-up. It deliberately
/// owns no project or playback state; local hit zones still perform the edit.
enum EditorTimelineGestureIntent: Equatable {
    case scrub
    case marker(UUID)
    case marquee
    case primaryMove(UUID)
    case keyboardTrim(KeyboardHintClip.ID, leading: Bool)
    case primaryTrim(UUID, RecordingSegmentTrimEdge)
    case primaryRetime(UUID)
    case zoomCreate
    case zoomMove(UUID)
    case zoomResize(UUID, leading: Bool)
    case motionCreate(EditorMotionTimelineTrack)
    case motion(EditorMotionTimelineTrack, UUID, EditorMotionTimelineEditMode)
    case overlayCreate
    case overlay(EditorOverlayTimelineKind, UUID, EditorMotionTimelineEditMode)

    var seeksDuringDrag: Bool {
        switch self {
        case .scrub, .primaryTrim, .primaryRetime:
            return true
        default:
            return false
        }
    }
}

struct EditorTimelineRulerPress {
    let start: CGPoint
    let playheadOffset: CGFloat?

    let marker: EditorRecordingMarker?
    let canToggleMarker: Bool
    let extendsSelection: Bool
    let stretchesMarker: Bool
    private let startsInMarkerSpace: Bool
    var markerDraft: EditorRecordingMarker?

    init(start: CGPoint, playheadX: CGFloat, visibleRange: ClosedRange<CGFloat>,
         marker: EditorRecordingMarker?, event: NSEvent, markerHeight: CGFloat) {
        self.start = start
        self.marker = marker
        stretchesMarker = event.modifierFlags.contains(.option)
        canToggleMarker = event.clickCount == 2 &&
            event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
        extendsSelection = !event.modifierFlags.intersection([.shift, .command]).isEmpty
        startsInMarkerSpace = marker == nil && start.y < markerHeight
        let hitsKnob = !startsInMarkerSpace && visibleRange.contains(playheadX)
            && TimelinePlayheadGeometry.knobHitArea(centerX: playheadX).offsetBy(dx: 0, dy: markerHeight).contains(start)
        playheadOffset = hitsKnob ? playheadX - start.x : nil
    }

    /// Decide once, before the first seek or selection. AppKit may deliver a
    /// fast diagonal pull as a single event already inside the first lane.
    func initialDrag(to point: CGPoint, scaleHeight: CGFloat, ended: Bool) -> EditorTimelineGestureIntent? {
        if playheadOffset != nil { return .scrub }
        // The space above the ticks is a reliable way to begin a marquee,
        // even if the first motion is sideways or directly above the knob.
        if startsInMarkerSpace || extendsSelection { return .marquee }
        let dx = abs(point.x - start.x), dy = point.y - start.y
        if dy >= 6, point.y >= scaleHeight || dy >= dx * 0.5 { return .marquee }
        if dx >= 12 || ended { return .scrub }
        return nil
    }
}

/// Observe the gesture only in the layers that react to it. A new press
/// does not change the size, environment or content root of the timeline.
@MainActor @Observable
final class EditorTimelineGestureOwnership {
    // Only the ruler and the affected lane need to follow a lifted overlay.
    var overlayDrag: EditorOverlayTimelineDrag?
    var overlayUsesSurface = false
    var hoveredOverlay: EditorSelection?
    private(set) var activeIntent: EditorTimelineGestureIntent? {
        didSet {
            if activeIntent == nil, keyboardTrim != nil { keyboardTrim = nil }
            let edge: UUID? = switch activeIntent {
            case .primaryTrim(let id, _), .primaryRetime(let id): id
            default: nil
            }
            if primaryEdgeID != edge {
                primaryEdgeID = edge
                primaryPreview = nil
            }
        }
    }

    // Only an actual trim should mount handles and re-evaluate filmstrips.
    private(set) var primaryEdgeID: UUID?
    var primaryPreview: PrimaryEdgePreview?
    var keyboardTrim: ClosedRange<Double>?

    func begin(_ intent: EditorTimelineGestureIntent) -> Bool {
        if let activeIntent { return activeIntent == intent }
        activeIntent = intent
        return true
    }

    func end(_ intent: EditorTimelineGestureIntent) {
        guard activeIntent == intent else { return }
        activeIntent = nil
    }

    func cancel() {
        activeIntent = nil
    }
}

extension OverlayTiming {
    func canSplitOverlay(at time: TimeInterval) -> Bool {
        time > startTime + 0.01 && time < endTime - 0.01
    }
}
