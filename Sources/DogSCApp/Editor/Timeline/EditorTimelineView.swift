import AppKit
import Observation
import RecorderCore
import SwiftUI

let editorTimelineDocumentCoordinateSpace = "editor.timeline.document"

/// Pure timing constraints for motion bars. A gesture can change only its own
/// typed clip and cannot cross a neighbour, reorder targets, or escape the
/// final output clock. 与缩放轨同一语义：可以拖到与邻段相接（回落休眠），
/// 落在回落窗口"洞口"时磁吸到最近的合法位置，间隙放不下则拒绝。
enum EditorMotionTimelinePresentation {
    static let minimumDuration: TimeInterval = 0.08


    static func bounds<Element>(
        for targetID: UUID,
        items: [Element],
        id: (Element) -> UUID,
        timing: (Element) -> TransitionTiming,
        timelineDuration: TimeInterval,
        itemsAreOrdered: Bool = false
    ) -> EditorMotionTimelineBounds? {
        let previousTiming: TransitionTiming?
        let nextTiming: TransitionTiming?
        if itemsAreOrdered {
            guard let index = items.firstIndex(where: { id($0) == targetID }) else {
                return nil
            }
            previousTiming = index > 0 ? timing(items[index - 1]) : nil
            nextTiming = items.indices.contains(index + 1) ? timing(items[index + 1]) : nil
        } else {
            let orderedIndices = items.indices.sorted { lhs, rhs in
                let lhsTiming = timing(items[lhs])
                let rhsTiming = timing(items[rhs])
                return lhsTiming.startTime == rhsTiming.startTime
                    ? id(items[lhs]).uuidString < id(items[rhs]).uuidString
                    : lhsTiming.startTime < rhsTiming.startTime
            }
            guard let position = orderedIndices.firstIndex(where: {
                id(items[$0]) == targetID
            }) else { return nil }
            previousTiming = position > 0
                ? timing(items[orderedIndices[position - 1]])
                : nil
            nextTiming = orderedIndices.indices.contains(position + 1)
                ? timing(items[orderedIndices[position + 1]])
                : nil
        }
        let previousEnd = previousTiming?.endTime ?? 0
        let previousClear = previousTiming?.effectEndTime ?? 0
        let nextStart = nextTiming?.startTime ?? timelineDuration
        return EditorMotionTimelineBounds(
            previousEnd: max(previousEnd, 0),
            previousClear: max(previousClear, 0),
            nextStart: max(nextStart, 0)
        )
    }

    static func adjustedTiming(
        original: TransitionTiming,
        mode: EditorMotionTimelineEditMode,
        delta: TimeInterval,
        bounds: EditorMotionTimelineBounds,
        timelineDuration: TimeInterval
    ) -> TransitionTiming {
        guard delta.isFinite, timelineDuration.isFinite, timelineDuration > 0 else {
            return original
        }
        let previousEnd = max(bounds.previousEnd, 0)
        let previousClear = max(bounds.previousClear, 0)
        let nextStart = min(max(bounds.nextStart, 0), timelineDuration)
        let ownReturn = max(original.returnDuration, 0)
        var timing = original
        timing.preserveTransitionIntent()

        func isValid(start: TimeInterval, end: TimeInterval) -> Bool {
            let touchesPrevious = start <= previousEnd + ZoomInterpolator.adjacencyTolerance
                && start >= previousEnd - 0.000_1
            let clearsPrevious = start >= previousClear - 0.000_1
            let touchesNext = nextStart - end <= ZoomInterpolator.adjacencyTolerance
                && end <= nextStart + 0.000_1
            let clearsNext = end + ownReturn <= nextStart + 0.000_1
            return (touchesPrevious || clearsPrevious) && (touchesNext || clearsNext)
        }

        func snap(
            proposed: TimeInterval,
            lower: TimeInterval,
            upper: TimeInterval,
            candidates: [TimeInterval],
            value: (TimeInterval) -> (start: TimeInterval, end: TimeInterval)
        ) -> TimeInterval? {
            let clamped = min(max(proposed, lower), upper)
            let probe = value(clamped)
            if isValid(start: probe.start, end: probe.end) { return clamped }
            let valid = candidates.filter { candidate in
                guard candidate >= lower - 0.000_1, candidate <= upper + 0.000_1 else { return false }
                let probe = value(candidate)
                return isValid(start: probe.start, end: probe.end)
            }
            return valid.min { abs($0 - proposed) < abs($1 - proposed) }
        }

        switch mode {
        case .move:
            let lower = previousEnd
            let upper = nextStart - original.duration
            // 间隙连片段区间本身都放不下（贴住两侧也不够长）：拒绝移动。
            guard upper >= previousEnd - 0.000_1 else { return original }
            let proposed = original.startTime + delta
            let candidates = [previousEnd, previousClear, upper, upper - ownReturn]
            guard let start = snap(
                proposed: proposed,
                lower: lower,
                upper: max(upper, lower),
                candidates: candidates,
                value: { ($0, $0 + original.duration) }
            ) else { return original }
            timing.startTime = start

        case .leading:
            let lower = previousEnd
            let upper = original.endTime - minimumDuration
            guard upper >= previousEnd - 0.000_1 else { return original }
            let proposed = original.startTime + delta
            let candidates = [previousEnd, previousClear, upper]
            guard let start = snap(
                proposed: proposed,
                lower: lower,
                upper: max(upper, lower),
                candidates: candidates,
                value: { ($0, original.endTime) }
            ) else { return original }
            timing.startTime = start
            timing.duration = original.endTime - start

        case .trailing:
            let lower = original.startTime + minimumDuration
            let upper = nextStart
            let proposed = original.endTime + delta
            let candidates = [upper, upper - ownReturn, lower]
            guard let end = snap(
                proposed: proposed,
                lower: lower,
                upper: max(upper, lower),
                candidates: candidates,
                value: { (original.startTime, $0) }
            ) else { return original }
            timing.duration = end - original.startTime
        }
        if abs(timing.startTime - original.startTime) > 0.000_001 {
            timing.leadInDuration = min(timing.requestedLeadInDuration, timing.duration)
            timing.leadInProgressOffset = 0
        }
        if abs(timing.endTime - original.endTime) > 0.000_001 {
            timing.returnProgressOffset = 0
        }
        return timing
    }
}

enum EditorTimelineScrollWheelIntent: Equatable {
    case horizontalScroll
    case zoom
}

enum EditorTimelineScrollWheelPolicy {
    static func intent(deltaX: CGFloat, deltaY: CGFloat) -> EditorTimelineScrollWheelIntent {
        // Precision trackpads often report a small Y component during a
        // deliberate horizontal swipe. Let NSScrollView consume that gesture;
        // treating the noise as zoom changes the whole document width and is
        // perceived as a hard hitch in the middle of scrolling.
        abs(deltaX) > abs(deltaY) ? .horizontalScroll : .zoom
    }
}

enum EditorTimelineRangeCreationPolicy {
    static let minimumHorizontalDrag: CGFloat = 4

    static func shouldCommit(horizontalTranslation: CGFloat) -> Bool {
        horizontalTranslation.isFinite
            && abs(horizontalTranslation) >= minimumHorizontalDrag
    }
}

struct EditorTimelineRulerTick: Equatable {
    let time: TimeInterval
    let isMajor: Bool
}

struct EditorTimelineRulerScaleLayer: Equatable {
    let majorStep: TimeInterval
    let opacity: Double
}

/// Fixed nine marks leave a highly zoomed viewport with no readable time
/// context. Choose pleasant intervals from the actual document width instead.
enum EditorTimelineRulerPresentation {
    static func majorStep(
        duration: TimeInterval,
        width: CGFloat,
        targetSpacing: CGFloat = 128
    ) -> TimeInterval {
        guard duration.isFinite, duration > 0, width.isFinite, width > 0 else { return 1 }
        let rawStep = duration / max(Double(width / max(targetSpacing, 1)), 1)
        let magnitude = pow(10, floor(log10(max(rawStep, 0.000_1))))
        let normalized = rawStep / magnitude
        let nice: Double
        if normalized <= 1 { nice = 1 }
        else if normalized <= 2 { nice = 2 }
        else if normalized <= 5 { nice = 5 }
        else { nice = 10 }
        return nice * magnitude
    }

    /// A ruler needs readable 1/2/5 time divisions, but replacing the complete
    /// tick set at each division boundary makes an otherwise continuous zoom
    /// look like it jumped. Blend the adjacent levels across the whole scale
    /// interval so the finer ticks arrive progressively and the coarser ticks
    /// leave at the same rate.
    static func scaleLayers(
        duration: TimeInterval,
        width: CGFloat,
        targetSpacing: CGFloat = 128
    ) -> [EditorTimelineRulerScaleLayer] {
        guard duration.isFinite, duration > 0, width.isFinite, width > 0 else {
            return []
        }
        let rawStep = duration / max(Double(width / max(targetSpacing, 1)), 1)
        let coarseStep = majorStep(
            duration: duration,
            width: width,
            targetSpacing: targetSpacing
        )
        let fineStep = nextFinerStep(than: coarseStep)
        let denominator = log(coarseStep / fineStep)
        let rawProgress = denominator > 0
            ? log(coarseStep / max(rawStep, fineStep)) / denominator
            : 0
        let progress = min(max(rawProgress, 0), 1)
        if progress <= 0.001 {
            return [EditorTimelineRulerScaleLayer(majorStep: coarseStep, opacity: 1)]
        }
        if progress >= 0.999 {
            return [EditorTimelineRulerScaleLayer(majorStep: fineStep, opacity: 1)]
        }
        return [
            EditorTimelineRulerScaleLayer(
                majorStep: coarseStep,
                opacity: 1 - progress
            ),
            EditorTimelineRulerScaleLayer(
                majorStep: fineStep,
                opacity: progress
            ),
        ]
    }

    /// Build only the ticks inside the buffered viewport. This removes the old
    /// full-document array replacement at a ruler level boundary and keeps the
    /// synchronous Canvas cheap even for a multi-hour project at 120×.
    static func visibleTicks(
        majorStep: TimeInterval,
        duration: TimeInterval,
        width: CGFloat,
        visibleRange: ClosedRange<CGFloat>,
        guardBand: CGFloat = 80
    ) -> [EditorTimelineRulerTick] {
        guard majorStep.isFinite, majorStep > 0,
              duration.isFinite, duration > 0,
              width.isFinite, width > 0 else {
            return []
        }
        let lower = max(visibleRange.lowerBound - max(guardBand, 0), 0)
        let upper = min(visibleRange.upperBound + max(guardBand, 0), width)
        let lowerTime = duration * Double(lower / width)
        let upperTime = duration * Double(upper / width)
        let minorStep = majorStep / 2
        let firstIndex = max(Int(floor(lowerTime / minorStep)) - 1, 0)
        let finalIndex = min(
            Int(ceil(upperTime / minorStep)) + 1,
            Int(floor(duration / minorStep))
        )
        guard finalIndex >= firstIndex else { return [] }
        return (firstIndex...finalIndex).map { index in
            EditorTimelineRulerTick(
                time: min(Double(index) * minorStep, duration),
                isMajor: index.isMultiple(of: 2)
            )
        }
    }

    private static func nextFinerStep(than step: TimeInterval) -> TimeInterval {
        guard step.isFinite, step > 0 else { return 0.5 }
        let magnitude = pow(10, floor(log10(step)))
        let normalized = step / magnitude
        if normalized <= 1.000_001 { return 5 * magnitude / 10 }
        if normalized <= 2.000_001 { return magnitude }
        return 2 * magnitude
    }
}

/// Keeps interactive timeline views bounded to the portion of the document
/// that can actually become visible. The native scroll view still owns the
/// complete document and all hit testing continues to use the complete model;
/// this only limits SwiftUI view creation to a buffered viewport window.
enum EditorTimelineViewportPresentation {
    /// Bounds notifications are coalesced for scrolling performance. A
    /// structural edit can render before that notification is delivered, so
    /// culling must read the live native viewport whenever it is available.
    static func visibleDocumentRange(
        documentWidth: CGFloat,
        nativeVisibleRect: CGRect?,
        fallback: ClosedRange<CGFloat>,
        layoutZoom: Double? = nil
    ) -> ClosedRange<CGFloat> {
        let width = max(documentWidth.isFinite ? documentWidth : 0, 1)
        let range: ClosedRange<CGFloat>
        if let rect = nativeVisibleRect,
           rect.minX.isFinite, rect.maxX.isFinite, rect.width > 1, rect.height > 0 {
            // SwiftUI lays out the new document before NSClipView has its
            // new frame. A stale width can cut the last label in half even
            // though both sizes share the same waveform cache window.
            // Keep the live scroll position, but size it to this layout.
            if let layoutZoom, layoutZoom >= 1, layoutZoom.isFinite {
                let span = TimelineAxis.documentWidth(width / CGFloat(layoutZoom))
                let left = min(max(rect.minX, -TimelineAxis.inset), width + TimelineAxis.inset - span)
                range = left...(left + span)
            } else {
                range = rect.minX...rect.maxX
            }
        } else {
            range = fallback
        }
        let lower = min(max(range.lowerBound, 0), width)
        let upper = min(max(range.upperBound, lower), width)
        return lower...upper
    }

    static func bufferedDocumentRange(
        documentWidth: CGFloat,
        visibleRange: ClosedRange<CGFloat>,
        minimumGuardBand: CGFloat = 160
    ) -> ClosedRange<CGFloat> {
        let safeWidth = max(documentWidth.isFinite ? documentWidth : 0, 1)
        let lower = min(max(visibleRange.lowerBound, 0), safeWidth)
        let upper = min(max(visibleRange.upperBound, lower), safeWidth)
        let measuredViewportWidth = upper - lower
        // Before the native scroll view resolves, 0...1 is only a sentinel.
        // Prepare a realistic first viewport instead of briefly materializing
        // either the complete document or a one-point strip.
        // Subtracting two fractional scroll positions makes a constant width
        // drift by a few ulps. That can push opposite edges across waveform
        // sample boundaries on alternate ticks, rebuilding the entire lane.
        // Stabilize only the bucket stride. Hit testing still uses native bounds.
        let viewportWidth = measuredViewportWidth > 1
            ? (measuredViewportWidth * 64).rounded() / 64
            : min(safeWidth, 1_200)
        let bucketWidth = max(viewportWidth / 2, minimumGuardBand)
        let windowBucket = max(Int(floor(lower / bucketWidth)) - 1, 0)
        let origin = CGFloat(windowBucket) * bucketWidth
        let end = min(max(origin + bucketWidth * 4, upper), safeWidth)
        return origin...max(end, min(origin + 1, safeWidth))
    }

    static func bufferedTimeRange(
        documentWidth: CGFloat,
        duration: TimeInterval,
        visibleRange: ClosedRange<CGFloat>,
        minimumGuardBand: CGFloat = 160
    ) -> ClosedRange<TimeInterval> {
        guard duration.isFinite, duration > 0 else { return 0...0 }
        let safeWidth = max(documentWidth.isFinite ? documentWidth : 0, 1)
        let documentRange = bufferedDocumentRange(
            documentWidth: safeWidth,
            visibleRange: visibleRange,
            minimumGuardBand: minimumGuardBand
        )
        let lower = duration * Double(documentRange.lowerBound / safeWidth)
        let upper = duration * Double(documentRange.upperBound / safeWidth)
        return lower...upper
    }

    /// Intervals are ordered and non-overlapping, so both viewport boundaries
    /// can be found without rescanning a long project on every scroll bucket.
    /// A small number of explicitly retained indices keeps an active offscreen
    /// selection or drag alive without turning that lookup back into O(n).
    static func visibleIntervalIndices<Element>(
        in elements: [Element],
        timeRange: ClosedRange<TimeInterval>,
        startTime: (Element) -> TimeInterval,
        endTime: (Element) -> TimeInterval,
        retainingIndices: [Int] = []
    ) -> [Int] {
        var lower = elements.startIndex
        var upper = elements.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if endTime(elements[middle]) < timeRange.lowerBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let start = lower

        upper = elements.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if startTime(elements[middle]) <= timeRange.upperBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let end = lower

        let retained = Array(Set(retainingIndices.filter(elements.indices.contains))).sorted()
        var result: [Int] = []
        result.reserveCapacity(end - start + retained.count)
        result.append(contentsOf: retained.lazy.filter { $0 < start })
        result.append(contentsOf: start..<end)
        result.append(contentsOf: retained.lazy.filter { $0 >= end })
        return result
    }

    /// Point markers are ordered by output time. Binary search prevents a
    /// long pointer-event recording from being scanned on every scroll bucket.
    static func visiblePointIndices<Element>(
        in elements: [Element],
        timeRange: ClosedRange<TimeInterval>,
        time: (Element) -> TimeInterval
    ) -> Range<Int> {
        var lower = elements.startIndex
        var upper = elements.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if time(elements[middle]) < timeRange.lowerBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let start = lower
        upper = elements.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if time(elements[middle]) <= timeRange.upperBound {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return start..<lower
    }
}

struct EditorTimelineWaveformPresentation {
    struct VisibleWindow: Equatable {
        let documentOriginX: CGFloat
        let width: CGFloat
        let outputStart: TimeInterval
        let outputDuration: TimeInterval
    }

    static func bufferedVisibleRange(
        documentWidth: CGFloat,
        visibleRange: ClosedRange<CGFloat>,
        minimumGuardBand: CGFloat = 160,
        samplingSpacing: CGFloat = 2
    ) -> ClosedRange<CGFloat> {
        let safeWidth = max(documentWidth.isFinite ? documentWidth : 0, 1)
        let bufferedRange = EditorTimelineViewportPresentation.bufferedDocumentRange(
            documentWidth: safeWidth,
            visibleRange: visibleRange,
            minimumGuardBand: minimumGuardBand
        )
        let rawOrigin = bufferedRange.lowerBound
        let rawEnd = bufferedRange.upperBound
        let spacing = max(samplingSpacing, 1)
        let snappedOrigin = max(floor(rawOrigin / spacing) * spacing, 0)
        let snappedEnd = min(ceil(rawEnd / spacing) * spacing, safeWidth)
        return snappedOrigin...max(snappedEnd, snappedOrigin + 1)
    }

    /// A highly zoomed timeline can be tens of thousands of points wide, but
    /// only about one viewport contributes visible waveform pixels. Keep one
    /// extra half-viewport on either side and move the window in half-viewport
    /// buckets. Small horizontal scrolls then reuse the exact same equatable
    /// Canvas instead of resampling both audio lanes on every native bounds
    /// notification.
    static func visibleWindow(
        documentWidth: CGFloat,
        outputDuration: TimeInterval,
        visibleRange: ClosedRange<CGFloat>,
        minimumGuardBand: CGFloat = 160,
        samplingSpacing: CGFloat = 2
    ) -> VisibleWindow {
        let safeWidth = max(documentWidth.isFinite ? documentWidth : 0, 1)
        let safeDuration = max(outputDuration.isFinite ? outputDuration : 0, 0.001)
        // Before the NSScrollView bridge resolves, the range is 0...1. The
        // helper substitutes a realistic viewport instead of briefly drawing
        // the whole zoomed document or showing only one point of waveform.
        // Its snapped boundaries also keep the two-pixel sampling phase stable
        // when the buffered window moves.
        let bufferedRange = bufferedVisibleRange(
            documentWidth: safeWidth,
            visibleRange: visibleRange,
            minimumGuardBand: minimumGuardBand,
            samplingSpacing: samplingSpacing
        )
        let snappedOrigin = bufferedRange.lowerBound
        let snappedEnd = bufferedRange.upperBound
        let windowWidth = max(snappedEnd - snappedOrigin, 1)
        return VisibleWindow(
            documentOriginX: snappedOrigin,
            width: windowWidth,
            outputStart: safeDuration * Double(snappedOrigin / safeWidth),
            outputDuration: safeDuration * Double(windowWidth / safeWidth)
        )
    }

    /// Use the slice already resolved through the shared preview/export plan.
    static func peak(
        samples: [Double],
        sourceRange: MediaTimeRange,
        slice: TimelineMediaSlice,
        sourceID: UUID? = nil,
        atOutputTime outputTime: TimeInterval
    ) -> Double {
        guard !samples.isEmpty,
              sourceID == nil || slice.sourceID == sourceID,
              let sourceTime = slice.sourceTime(atOutputTime: outputTime) else { return 0 }
        // Recording slices use asset timestamps. Inserted audio is placed at
        // available.start + sourceStart, so its slice is already track-relative.
        let position = slice.media == nil ? sourceTime - sourceRange.start : sourceTime
        return peak(samples: samples, duration: sourceRange.duration, atTrackTime: position)
    }

    static func peak(samples: [Double], duration: TimeInterval, atTrackTime position: TimeInterval) -> Double {
        guard !samples.isEmpty, position >= 0, position < duration else { return 0 }
        let progress = position / duration
        let index = min(max(Int(progress * Double(samples.count)), 0), samples.count - 1)
        return samples[index]
    }

    /// Normalize typical audible peaks instead of a single transient outlier.
    /// This affects only display; mute and authored segment gains still apply afterwards.
    static func displayAmplitudeGain(samples: [Double]) -> Double {
        var histogram = [Int](repeating: 0, count: 256)
        var audibleCount = 0
        for sample in samples where sample.isFinite && sample >= 0.03 {
            histogram[min(Int(min(sample, 1) * 255), 255)] += 1
            audibleCount += 1
        }
        guard audibleCount > 0 else { return 1 }
        let target = max(Int(Double(audibleCount) * 0.90), 1)
        var accumulated = 0
        for index in histogram.indices {
            accumulated += histogram[index]
            if accumulated >= target {
                return min(max(0.90 / max(Double(index) / 255, 0.03), 1), 12)
            }
        }
        return 1
    }

    static func volumeGain(
        at outputTime: TimeInterval,
        ranges: [EditorTimelineWaveformGainRange]
    ) -> Double {
        var lower = ranges.startIndex
        var upper = ranges.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if ranges[middle].endTime <= outputTime {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower < ranges.endIndex,
              outputTime >= ranges[lower].startTime else { return 0 }
        return ranges[lower].gain
    }
}

struct EditorTimelineWaveformData: Equatable, Sendable {
    let version: EditorMediaFileVersion
    let sourceRange: MediaTimeRange
    let samples: [Double]
    let displayGain: Double

    init(version: EditorMediaFileVersion, sourceRange: MediaTimeRange, samples: [Double], narration: Bool = false) {
        self.version = version
        self.sourceRange = sourceRange
        self.samples = samples
        self.displayGain = narration ? 1 : EditorTimelineWaveformPresentation.displayAmplitudeGain(samples: samples)
    }
}

struct CameraSyncAnchorDrag {
    let original: MediaSyncAnchor
    var draft: MediaSyncAnchor
}

enum EditorTimelineWaveformLane: Equatable {
    case system
    case microphone



}

struct EditorTimelineWaveformGainRange: Equatable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let gain: Double

    init(startTime: TimeInterval, endTime: TimeInterval, gain: Double) {
        self.startTime = startTime
        self.endTime = endTime
        self.gain = min(max(gain.isFinite ? gain : 0, 0), 1)
    }
}

enum EditorTimelineWaveformLoader {
    static func load(
        input: EditorMediaInput?,
        sourceRange: MediaTimeRange?,
        cached: EditorTimelineWaveformData?,
        cache: EditorTimelineWaveformCache = .shared
    ) async -> EditorTimelineWaveformData? {
        guard let input, let sourceRange else { return nil }
        if let cached,
           cached.version == input.version,
           cached.sourceRange == sourceRange {
            return cached
        }
        // 高密度采样支持超高缩放（120x）下每帧拥有 4~8 个采样点，细节更丰富。
        let sampleCount = min(max(Int(sourceRange.duration * 240), 1024), 36_000)
        if let samples = await cache.samples(
            for: input,
            sourceRange: sourceRange,
            sampleCount: sampleCount
        ) {
            return EditorTimelineWaveformData(
                version: input.version,
                sourceRange: sourceRange,
                samples: samples
            )
        }
        guard let samples = try? await MediaAnalyzer.waveform(
            input.url,
            sampleCount: sampleCount
        ) else { return nil }
        // A relink or atomic file replacement can race a long PCM decode.
        // Never save the replacement's peaks under the previous identity.
        guard !Task.isCancelled, EditorMediaFileVersion(url: input.url) == input.version else { return nil }
        await cache.store(
            samples,
            for: input,
            sourceRange: sourceRange,
            sampleCount: sampleCount
        )
        return EditorTimelineWaveformData(
            version: input.version,
            sourceRange: sourceRange,
            samples: samples
        )
    }
}

/// Owns timeline-only presentation and gesture state. The editor remains the
/// source of truth for editing and error display. Media inventory comes from
/// EditorMediaSession; transport and the output clock come from the sole
/// EditorPlaybackController.
@MainActor
@Observable
final class EditorTimelineLaneHover {
    var zoom: CGPoint?
    var motion: [EditorMotionTimelineTrack: CGPoint] = [:]
    /// Subtitle and effect lanes, which also create on click.
    var post: [TimelineLane: CGPoint] = [:]
}

/// Draws a lane's "+" create hint from the observed hover position.
struct EditorTimelineCreateIndicator: View {
    let hover: EditorTimelineLaneHover
    let ownership: EditorTimelineGestureOwnership
    let suspended: Bool
    let x: (EditorTimelineLaneHover) -> CGFloat?
    let fill: Color
    let ink: Color
    var size: CGFloat = 16

    var body: some View {
        // A drag can leave the pressed lane and cross an empty lane. Read
        // the shared owner here, even when AppKit keeps sending hover events.
        if !suspended, ownership.activeIntent == nil, let indicatorX = x(hover) {
            AppLineIcon(kind: .plus, size: size * 0.6)
                .foregroundStyle(ink)
                .frame(width: size, height: size)
                .background(Circle().fill(fill))
                .offset(x: indicatorX - size / 2)
                .transition(.identity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct EditorTimelineView: View {
    let context: EditorSessionContext
    let editorStore: EditorStore
    @ObservedObject private var timelinePreviewChannel: EditorPreviewChannel
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    /// Keeps playhead-dependent toolbar state (split enabled) current.
    let restingClock: EditorPlaybackRestingClock
    let isCameraSyncEditing: Bool
    /// Parent-window key-loss epoch. It changes even when the app itself stays
    /// active, for example when a system notification covers the editor.
    let windowDeactivationRevision: UInt64
    let panelHeight: CGFloat
    let layout: EditorWorkspaceLayout
    let onPreferredHeightChange: (CGFloat, Bool) -> Void
    let isLayoutTransitioning: Bool
    @Binding var visibleTracks: EditorTimelineTrackVisibility
    let history: EditorHistoryAvailability
    var selectedPrimarySegmentIDs: Set<UUID> {
        get { editorStore.selectedPrimarySegmentIDs }
        nonmutating set { editorStore.selectedPrimarySegmentIDs = newValue }
    }
    let clipClipboard: EditorClipClipboard
    let onError: (String) -> Void

    @Environment(\.undoManager) var undoManager
    @Environment(\.editorIsActive) var editorIsActive
    @Environment(\.displayScale) var displayScale
    @State private var lastHeightReportLayout: EditorWorkspaceLayout?
    @State var derivedPresentationCache: EditorTimelineDerivedPresentationCache
    @State var zoomControl: TimelineScaleControl
    var settledZoom: Double {
        get { zoomControl.viewport.zoom }
        nonmutating set { zoomControl.viewport.zoom = newValue }
    }
    var timelineZoom: Double {
        get { zoomControl.level }
        nonmutating set { zoomControl.level = newValue }
    }
    var timelineContentWidth: CGFloat {
        get { zoomControl.viewport.width }
        nonmutating set { zoomControl.viewport.width = newValue }
    }
    @State var timelineScrollView: NSScrollView?
    var timelineVisibleDocumentRange: ClosedRange<CGFloat> {
        get { zoomControl.viewport.visible }
        nonmutating set { zoomControl.viewport.visible = newValue }
    }
    @State var timelineBoundsObservation: NSObjectProtocol?
    @State var timelineViewportUpdate = EditorMainAction()
    @State var isTimelineTrackManagerPresented = false
    /// The track-name column can fold to icons for more timeline width.
    @AppStorage("editor.timeline.labelsCollapsed") var timelineLabelsCollapsed = false
    @State var timelineHoverLocation = EditorTimelineHoverLocation()
    // Only an explicit Option-cut target needs to update the ruler's controls.
    @State var hoveredTimelineCutPoint: CGPoint?
    @State var timelineZoomInputCoalescer = EditorTimelineZoomInputCoalescer()
    @State var isOptionHeld = false
    @State var modifierFlagsMonitor: Any?
    @State var hoverTrackingMonitor: Any?
    @State var hoverPreviewGate = EditorTimelineHoverPreviewGate()
    @State var primaryHover = EditorClipMembership()
    @State private var primaryHoverID: UUID?
    var hoveredPrimarySegmentID: UUID? {
        get { primaryHoverID }
        nonmutating set {
            guard newValue != primaryHoverID else { return }
            primaryHoverID = newValue
            primaryHover.replace(with: newValue.map { [$0] } ?? [])
        }
    }
    @State var draggedPrimarySegmentID: UUID?
    @State var primarySegmentDragTranslation: CGFloat = 0
    @State var primaryVisualTransferTarget: EditorDropLane?
    @State var primaryVisualTransferOffsetY: CGFloat = 0
    @State var primaryVisualTransferTime: TimeInterval = 0
    @State var visualTransferTask: Task<Void, Never>?
    @State var primaryReorderDraft: PrimarySegmentReorderDraft?
    @State var primaryReorderPreviewTimeline: ProjectTimeline?
    // Monitor tokens are lifetime management, never timeline presentation.
    // Publishing them invalidates every lane on button down and again on up.
    final class DragMonitors {
        var local: Any?
        var global: Any?
        var pressID: UInt64 = 0
        var modifiers: NSEvent.ModifierFlags?
    }
    /// The mouse event owns selection, even when the user releases a key
    /// before SwiftUI delivers the gesture. Live snapping still reads live keys.
    var timelinePressModifiers: NSEvent.ModifierFlags {
        dragMonitors.modifiers ?? NSEvent.modifierFlags
    }
    @State var dragMonitors = DragMonitors()
    var primaryPointerSession: PrimarySegmentPointerSession? {
        get { interactionMotion.primaryPointerSession }
        nonmutating set { interactionMotion.primaryPointerSession = newValue }
    }
    @State var interactionMotion = TimelineInteractionMotion()
    @State var primaryPickedUp = false
    var primaryTrimDraft: PrimarySegmentTrimDraft? {
        get { interactionMotion.trim }
        nonmutating set { interactionMotion.trim = newValue }
    }
    var primaryRetimeDraft: PrimarySegmentRetimeDraft? {
        get { interactionMotion.retime }
        nonmutating set { interactionMotion.retime = newValue }
    }
    /// 选择 (A) / 切割 (B).
    @State var timelineTool: EditorTimelineTool = .select
    /// Folded lane groups (画面叠加 / 柔化与突出), comma separated.
    @AppStorage("editor.timeline.collapsedGroups") var collapsedTimelineGroupsRaw = "effects"
    /// "还有 N 层 · 展开" was clicked: show every picture layer.
    @State var showsAllOverlayLayers = false
    /// A mergeable cut or a restorable source interval under the pointer.
    @State var hoveredCut: TimelineCutAction?
    @State var usesWaveformClips: Bool
    @Namespace var displayModeSelection
    /// 时间轴悬浮预览轴开关（Skimming）：默认关闭，主动开启后按悬浮位置预览。
    @AppStorage(AppPreferences.editorTimelineHoverPreviewEnabledKey)
    var isHoverPreviewEnabled = false
    @AppStorage("editorTimelineSnappingEnabled") var isSnappingEnabled = false
    @State var manualZoomDragStart: TimeInterval?
    @State var manualZoomDragEnd: TimeInterval?
    /// Pointer over the zoom/motion lanes. Held in @State without observing
    /// it, so moving the mouse redraws only the small "+" indicator.
    @State var laneHover = EditorTimelineLaneHover()
    @State var hoveredZoomID: UUID?
    @State var zoomGestureOrigin: ZoomAnimationClip?
    @State var zoomTrackDrag: ZoomTrackDrag?
    @State var liftedEffectID: UUID?
    @State var hoveredMotionClip: EditorMotionTimelineClip?
    @State var motionGestureOrigin: EditorMotionTimelineGestureOrigin?
    @State var motionTrackDrag: MotionTrackDrag?
    @State var motionCreateDrag: MotionCreateDragState?
    var hoveredOverlaySelection: EditorSelection? {
        get { gestureOwnership.hoveredOverlay }
        nonmutating set { gestureOwnership.hoveredOverlay = newValue }
    }
    var overlayPointerPress: EditorOverlayPointerPress? {
        get { interactionMotion.overlayPointerPress }
        nonmutating set { interactionMotion.overlayPointerPress = newValue }
    }
    var overlayTimelineDrag: EditorOverlayTimelineDrag? {
        get { gestureOwnership.overlayDrag }
        nonmutating set { gestureOwnership.overlayDrag = newValue }
    }
    var overlayUsesSurface: Bool {
        get { gestureOwnership.overlayUsesSurface }
        nonmutating set { gestureOwnership.overlayUsesSurface = newValue }
    }
    @State var overlayCreateLane: TimelineLane?
    @State var overlayCreateStart: TimeInterval?
    @State var overlayCreateRange: ClosedRange<TimeInterval>?
    @State var subtitleCreateRange: ClosedRange<TimeInterval>?
    /// Vertical follow and target track while a clip is dragged across tracks.
    @State var overlayDragOffsetY: CGFloat = 0
    var overlayDragOriginY: CGFloat? {
        get { interactionMotion.overlayOriginY }
        nonmutating set { interactionMotion.overlayOriginY = newValue }
    }
    @State var overlayDragTarget: EditorDropLane?
    /// Track under a media item dragged in from the library.
    @State var primaryVisualDropLane: TimelineLane?
    var mediaDropLane: TimelineLane? { recordingDropPreview.lane ?? primaryVisualDropLane }
    var timelineMediaDragActive: Bool { recordingDropPreview.isActive }
    /// Insertion point while a library item hovers over the main track.
    @State var mainTrackDropX: CGFloat?
    @State var recordingDropPreview = EditorRecordingDropPreview()
    /// EDT-055: clips selected together (besides primary segments, which keep
    /// their own set). The inspector receives the full group on release.
    var multiSelection: Set<EditorSelection> {
        get { editorStore.timelineGroupDraft }
        nonmutating set {
            if editorStore.timelineGroupDraft != newValue { editorStore.timelineGroupDraft = newValue }
        }
    }
    @State var rangeAnchor: EditorSelection?
    @State var effectGripClickTarget: EditorSelection?
    @State var effectPressSelection: (items: Set<EditorSelection>, primary: Set<UUID>, modifiers: NSEvent.ModifierFlags)?
    @State var marqueeModel = TimelineMarqueeModel()
    @State var rulerPress: EditorTimelineRulerPress?
    /// Start timings of the other selected clips while a group is dragged.
    @State var overlayGroupOriginals: [EditorSelection: OverlayTiming] = [:]
    /// Lanes the user hid from the track menu (presentation only).
    @AppStorage("editor.timeline.hiddenPostLanes") var hiddenPostLanesRaw = ""
    // The ownership check is consumed by event handlers, never drawn.
    var timelineInteractionID: UUID? {
        get { interactionMotion.interactionID }
        nonmutating set { interactionMotion.interactionID = newValue }
    }
    @State var emptyClickClearsSelection = false
    @State var pressHadMediaSelection = false
    @State var primarySeamCue: TimelineSeamCue?
    @State var timelineSnap = EditorTimelineMagneticSnap()
    @State var gestureOwnership = EditorTimelineGestureOwnership()
    @State var deleteKeyMonitor: Any?
    @State var clipboardContextTime: TimeInterval?
    @State var clipPasteTask: Task<Void, Never>?
    @State var attributeNotice: (id: UUID, text: String)?
    @State var systemWaveforms: [UUID: EditorTimelineWaveformData] = [:]
    @State var microphoneWaveforms: [UUID: EditorTimelineWaveformData] = [:]
    @State private var resolvedFiles: EditorTimelineMediaFiles?
    private var mediaScope: EditorTimelineMediaFiles.Scope {
        .init(session: editorStore.sessionID, packageURL: context.projectIdentity.packageURL)
    }
    var timelineFiles: EditorTimelineMediaFiles? {
        resolvedFiles?.scope == mediaScope ? resolvedFiles : nil
    }
    private var mediaRequest: EditorTimelineMediaFiles.Request? {
        editorIsActive ? .init(scope: mediaScope, revision: editorStore.timelineRevision) : nil
    }

    private func refreshTimelineFiles() async {
        guard let request = mediaRequest,
              let files = await EditorTimelineMediaFiles.resolve(editorStore.project.timeline, in: request.scope),
              !Task.isCancelled, request == mediaRequest, files != resolvedFiles else { return }
        resolvedFiles = files
    }
    /// Inserted or reattached sound on the main track, keyed by authored path.
    @State var insertedWaveforms: [String: EditorTimelineWaveformData] = [:]
    var selectedCameraSyncAnchorID: UUID? {
        get { editorStore.cameraSyncSelection }
        nonmutating set { editorStore.cameraSyncSelection = newValue }
    }
    @State var cameraSyncAnchorDrag: CameraSyncAnchorDrag?

    init(
        context: EditorSessionContext,
        editorStore: EditorStore,
        mediaSession: EditorMediaSession,
        playbackController: EditorPlaybackController,
        isCameraSyncEditing: Bool,
        windowDeactivationRevision: UInt64 = 0,
        panelHeight: CGFloat = 320,
        layout: EditorWorkspaceLayout = EditorWorkspaceLayout(size: CGSize(width: 1510, height: 980)),
        visibleTracks: Binding<EditorTimelineTrackVisibility>,
        history: EditorHistoryAvailability = EditorHistoryAvailability(),
        clipClipboard: EditorClipClipboard = .shared,
        onError: @escaping (String) -> Void,
        isLayoutTransitioning: Bool = false,
        onPreferredHeightChange: @escaping (CGFloat, Bool) -> Void = { _, _ in }
    ) {
        self.context = context
        self.isLayoutTransitioning = isLayoutTransitioning
        _usesWaveformClips = State(initialValue: UserDefaults.standard.bool(forKey: "cn.laogou.dogsc.editor.waveform-clips"))
        self.editorStore = editorStore
        _timelinePreviewChannel = ObservedObject(wrappedValue: editorStore.timelinePreview.timelineChannel)
        self.mediaSession = mediaSession
        self.playbackController = playbackController
        self.restingClock = playbackController.restingClock
        self.isCameraSyncEditing = isCameraSyncEditing
        self.windowDeactivationRevision = windowDeactivationRevision
        self.panelHeight = panelHeight
        self.layout = layout
        self.onPreferredHeightChange = onPreferredHeightChange
        _visibleTracks = visibleTracks
        self.history = history
        self.clipClipboard = clipClipboard
        self.onError = onError
        let zoom = AppPreferences.timelineZoom(for: editorStore.project)
        _zoomControl = State(initialValue: TimelineScaleControl(zoom))
        _derivedPresentationCache = State(
            initialValue: EditorTimelineDerivedPresentationCache()
        )
    }

    var playbackTime: TimeInterval { playbackController.outputTime }



    var sourceDurations: [UUID: TimeInterval] {
        mediaSession.sourceDurations
    }

    var timelineMap: TimelineMap? {
        // Structural edits are committed to the project before AVFoundation
        // finishes rebuilding preview media. Derive lane geometry and the
        // displayed total immediately from that committed sequence; otherwise
        // clips move first while the clock keeps the previous duration and
        // then visibly snaps into place when preparation completes.
        if !sourceDurations.isEmpty,
           let current = derivedPresentationCache.timelineMap(
               sourceSequence: editorStore.project.timeline.sourceSequence,
               sourceDurations: sourceDurations
           ) {
            return current
        }
        return mediaSession.mediaPlan?.timelineMap
    }

    var timelineDuration: TimeInterval {
        if let currentDuration = timelineMap?.outputDuration,
           currentDuration > 0 {
            return currentDuration
        }
        if mediaSession.outputDuration > 0 {
            return mediaSession.outputDuration
        }
        let project = editorStore.project
        let zoomEnd = project.zoomAnimations.map(\.endTime).max() ?? 0
        let screenMotionEnd = project.timeline.screenMotionClips
            .map(\.timing.endTime).max() ?? 0
        let cameraMotionEnd = project.timeline.cameraMotionClips
            .map(\.timing.endTime).max() ?? 0
        let mosaicEnd = project.timeline.mosaicClips
            .map(\.timing.endTime).max() ?? 0
        let stickerEnd = project.timeline.stickerClips
            .map(\.timing.endTime).max() ?? 0
        let effectEnd = [
            zoomEnd,
            screenMotionEnd,
            cameraMotionEnd,
            mosaicEnd,
            project.timeline.screenEffectClips.map(\.timing.endTime).max() ?? 0,
            stickerEnd,
        ].max() ?? 0
        return max(effectEnd, 1)
    }

    /// Convert the stable viewport hover to document coordinates only when a
    /// timeline operation actually needs it. NSScrollView moves its cached
    /// document layers without publishing a SwiftUI state change per pixel.
    var hoveredTimelineViewportY: CGFloat? { timelineHoverLocation.viewportPoint?.y }

    var selectedZoomID: UUID? {
        get {
            guard case let .zoom(id) = editorStore.timelineFocus.zoom else { return nil }
            return id
        }
        nonmutating set {
            editorStore.selection = newValue.map(EditorSelection.zoom) ?? .zoomTrack
        }
    }

    var selectedPrimarySegmentID: UUID? {
        editorStore.timelineFocus.primaryID
    }

    var selectedScreenMotionID: UUID? {
        guard case let .screenMotion(id) = editorStore.timelineFocus.screenMotion else { return nil }
        return id
    }

    var selectedCameraMotionID: UUID? {
        editorStore.timelineFocus.cameraMotionID
    }

    /// One activation path for mouse, keyboard and accessibility. Timed clips
    /// reveal themselves only when the playhead is outside their authored
    /// interval, so an intentional frame inside the clip is never disturbed.
    func activateTimelineSelection(_ selection: EditorSelection,
                                   extendingWith flags: NSEvent.ModifierFlags? = nil) {
        let modifiers = flags ?? timelinePressModifiers
        // A pending mouse-up can outlive the clip hit on mouse-down.
        guard EditorTimelineSelectionPresentation.reconcilingSelection(
            selection, in: editorStore.project.timeline
        ) == selection else { return }
        editorStore.claimTimelineKeyboardFocus()
        primaryTrimDraft = nil
        primaryRetimeDraft = nil
        // Use the modifiers from the press, before any selection/drag edit.
        if modifiers.contains(.shift) || modifiers.contains(.command), Self.isGroupSelectable(selection) {
            toggleInMultiSelection(selection, modifiers: modifiers)
            return
        }
        rangeAnchor = selection
        multiSelection = []
        selectedPrimarySegmentIDs = []
        editorStore.selection = selection
        guard let revealTime = EditorTimelineSelectionReveal.time(
            for: selection,
            in: editorStore.project,
            currentTime: playbackTime,
            outputDuration: timelineDuration
        ) else { return }
        playbackController.seek(to: revealTime, pausing: true)
    }

    var showsScreenMotionTimeline: Bool { visibleTracks.contains(.screenMotion) && !motionGroupFolded }
    var showsCameraMotionTimeline: Bool { visibleTracks.contains(.cameraMotion) && !motionGroupFolded }
    var showsZoomTimeline: Bool { visibleTracks.contains(.zoom) && !motionGroupFolded }

    var showsOverlayTimeline: Bool {
        !visibleTracks.intersection(.overlays).isEmpty
    }

    var showsSystemWaveform: Bool { mediaSession.hasSystemAudio }
    var showsMicrophoneWaveform: Bool { mediaSession.hasMicrophoneAudio }

    var showsClipWaveforms: Bool {
        showsSystemWaveform || showsMicrophoneWaveform || !insertedWaveforms.isEmpty
    }

    var cameraSyncSourceID: UUID? {
        guard let timelineMap else { return nil }
        return timelineMap.sourcePosition(atOutputTime:
            EditorPlaybackClockPolicy.frameLookupTime(playbackTime, duration: timelineMap.outputDuration))?.sourceID
    }

    var cameraSyncMedia: ProjectMediaManifest? {
        cameraSyncSourceID.flatMap { editorStore.project.source($0)?.media }
    }

    var showsCameraSyncTimeline: Bool {
        isCameraSyncEditing && cameraSyncMedia?.camera != nil
    }

    var cameraSyncAnchors: [MediaSyncAnchor] { cameraSyncMedia?.camera?.syncAnchors ?? [] }

    var cameraSyncBaselineOffset: TimeInterval {
        guard let camera = cameraSyncMedia?.camera else { return 0 }
        return camera.sourceStartTime - (cameraSyncMedia?.microphone?.sourceStartTime ?? 0)
    }

    /// A lip-sync correction smaller than one captured camera frame is hard to
    /// judge by eye. Keep 40 ms as the useful minimum even for higher-FPS
    /// sources, while slower cameras still advance by one native frame.
    var cameraSyncAdjustmentStep: TimeInterval {
        let frameRate = max(cameraSyncSourceID.map { mediaSession.inventories(for: $0).camera.videoFrameRate ?? 25 } ?? 25, 1)
        return max(1 / frameRate, 0.040)
    }

    var cameraSyncAdjustmentStepMilliseconds: Int {
        Int((cameraSyncAdjustmentStep * 1_000).rounded())
    }

    private func handleTimelineSelection(_ selection: EditorSelection?) {
        if selectedCameraSyncAnchorID != nil {
            dismissCameraSyncSelection()
        }
        // Selecting something outside the group (e.g. on the canvas)
        // ends the group selection.
        let modifiers = timelinePressModifiers
        if !multiSelection.isEmpty, !marqueeModel.isActive,
           !modifiers.contains(.shift), !modifiers.contains(.command) {
            let kept: Bool = switch selection {
            case let .primarySegment(id)?: selectedPrimarySegmentIDs.contains(id)
            case let item?: multiSelection.contains(item)
            case nil: false
            }
            if !kept { multiSelection = [] }
        }
        guard case let .primarySegment(id) = selection,
              primaryTrimDraft?.segmentID == id
                || primaryRetimeDraft?.segmentID == id else {
            if primaryTrimDraft != nil { primaryTrimDraft = nil }
            if primaryRetimeDraft != nil { primaryRetimeDraft = nil }
            return
        }
    }

    private var holdsTimelineLayout: Bool {
        isLayoutTransitioning || (timelineScrollView?.documentView as? NativeTimelineDocument)?.isZoomingWindow == true
    }

    /// Resolve the timeline's media width only inside consumers that lay out
    /// clips. Keeping this inside the document avoids invalidating unrelated
    /// track labels or the surrounding vertical scroll layout on zoom.
    private func mediaWidth(for viewportWidth: CGFloat, canvas: Bool = false) -> CGFloat {
        if holdsTimelineLayout && timelineContentWidth > 1 { return timelineContentWidth }
        // The AppKit scroll view already tracks live zoom. Rebuilding it
        // on release would force a second, window-wide layout. Its hosted
        // content observes only the committed zoom for hit-testing.
        return TimelineAxis.mediaWidth(viewportWidth) * CGFloat(canvas ? settledZoom : timelineZoom)
    }

    func reconcileViewport(_ viewportWidth: CGFloat) {
        guard !holdsTimelineLayout else { return }
        let next = mediaWidth(for: viewportWidth)
        if abs(timelineContentWidth - next) > 0.5 { timelineContentWidth = next }
    }

    var body: some View {
        let duration = max(timelineDuration, 0.001)
        return EditorTimelineColumnLayout(labelWidth: timelineLabelWidth) { presentedLabelWidth in
        VStack(spacing: 0) {
            // Split/delete use selection, unlike the scroll document below.
            EditorViewScope { timelineControls() }
            EditorFadingHairline(opacity: 0.08)
                .frame(height: timelineDividerHeight, alignment: .center)
            GeometryReader { geometry in
                let viewportWidth = holdsTimelineLayout && timelineContentWidth > 1
                    ? TimelineAxis.documentWidth(timelineContentWidth / CGFloat(max(1, timelineZoom)))
                    : max(geometry.size.width - presentedLabelWidth, 1)
                ScrollView(.vertical, showsIndicators: true) {
                HStack(alignment: .top, spacing: 0) {
                    timelineLabels
                        .frame(width: presentedLabelWidth)

                    NativeEditorTimelineScrollView(
                        playbackController: playbackController,
                        mediaContentWidth: mediaWidth(for: viewportWidth),
                        duration: duration,
                        documentHeight: timelineDocumentHeight,
                        onZoomEvent: handleTimelineZoomEvent,
                        onWindowZoom: beginWindowZoom,
                        onPan: beginTimelinePan,
                        onResolve: { resolved in
                            guard timelineScrollView !== resolved else { return }
                            timelineScrollView = resolved
                            installTimelineBoundsObservation(on: resolved)
                        },
                        content: timelineCanvas(
                            width: mediaWidth(for: viewportWidth, canvas: true),
                            duration: duration
                        )
                    )
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        if case .ended = phase {
                            clearTimelineHoverLocation()
                        }
                    }
                }
                .frame(height: timelineDocumentHeight, alignment: .top)
                .background { timelineRowGrid(labelWidth: presentedLabelWidth).allowsHitTesting(false) }
                .frame(minHeight: timelineViewportHeight, alignment: .top)
                .background { Color.clear.contentShape(Rectangle()).onTapGesture { clearTimelineSelection() } }
                .overlay(alignment: .topLeading) {
                    EditorViewScope {
                        NativeTimelinePlayheadView(
                            playbackController: playbackController,
                            duration: duration,
                            scrollView: timelineScrollView,
                            leadingInset: presentedLabelWidth,
                            documentWidth: mediaWidth(for: viewportWidth),
                            isEmphasized: gestureOwnership.activeIntent == .scrub
                        )
                    }
                    .frame(height: max(0, timelineDocumentHeight - timelineMarkerHeight))
                    .padding(.top, timelineMarkerHeight)
                    .allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    TimelineInteractionSurface(motion: interactionMotion, scroll: timelineScrollView, rulerHeight: timelineRulerHeight)
                        .frame(maxWidth: .infinity)
                        .frame(height: timelineCanvasHeight)
                        .padding(.leading, presentedLabelWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .overlay(alignment: .topLeading) {
                    // Keep the button above the independently composited playhead.
                    EditorViewScope {
                        if hoveredCut != nil {
                            primaryCutTip(width: primaryInteractionWidth, duration: duration)
                                .offset(x: presentedLabelWidth)
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    EditorViewScope {
                        AgentTimelineSurface(
                            activity: editorStore.agentTimelineActivity,
                            scrollView: timelineScrollView,
                            suspended: !editorIsActive || gestureOwnership.activeIntent != nil
                                || timelineMediaDragActive || draggedPrimarySegmentID != nil
                        ) { agentTimelineLayout(duration: duration, width: mediaWidth(for: viewportWidth)) }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: timelineCanvasHeight)
                    .padding(.leading, presentedLabelWidth)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                }
                .onAppear { reconcileViewport(viewportWidth) }
                .task(id: playbackController.voiceover.recordingLane) {
                    guard let lane = playbackController.voiceover.recordingLane else { return }
                    await Task.yield()
                    guard !Task.isCancelled, playbackController.voiceover.recordingLane == lane else { return }
                    revealLowerLane(.audio(lane), preview: false)
                }
                .task(id: recordingDropPreview.lane) {
                    guard let lane = recordingDropPreview.lane, draggingSound else { return }
                    // The temporary audio row must have reached AppKit layout.
                    await Task.yield()
                    guard !Task.isCancelled, recordingDropPreview.lane == lane else { return }
                    revealLowerLane(lane, preview: true)
                }
                .onChange(of: editorStore.selection) { _, selection in
                    if case .screenEffect = selection {
                        visibleTracks.formUnion(.overlays)
                        let expanded = collapsedLaneGroups.subtracting([Self.motionGroupKey, TimelinePostLane.effects.rawValue])
                        if expanded != collapsedLaneGroups { collapsedTimelineGroupsRaw = expanded.sorted().joined(separator: ",") }
                        DispatchQueue.main.async { revealLowerLane(.screenEffects, preview: false) }
                        return
                    }
                    guard case let .audioClip(id) = selection,
                          let clip = editorStore.project.timeline.audioClips.first(where: { $0.id == id })
                    else { return }
                    DispatchQueue.main.async { revealLowerLane(.audio(clip.lane), preview: false) }
                }
                .onChange(of: viewportWidth) { _, newWidth in
                    guard !holdsTimelineLayout else { return }
                    (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection()
                    reconcileViewport(newWidth)
                }
                .onChange(of: timelineViewportHeight) { _, _ in
                    timelineZoomInputCoalescer.cancel()
                    (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection()
                }
                .onChange(of: isLayoutTransitioning) { _, transitioning in
                    guard !transitioning else { return }
                    (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection()
                    reconcileViewport(viewportWidth)
                }
            }
            .frame(height: timelineViewportHeight)
            .background(EditorTheme.chromeBar)
            HStack(spacing: 0) {
                EditorViewScope { timelineOverviewReadout }.frame(width: presentedLabelWidth)
                EditorViewScope {
                    NativeTimelineOverviewView(
                        scrollView: timelineScrollView,
                        playbackController: playbackController,
                        duration: duration,
                        contentWidth: timelineContentWidth > 1 ? timelineContentWidth : nil,
                        markers: derivedPresentationCache.overviewMarkers(for: editorStore, segments: timelineMap?.segments ?? [],
                                                                         duration: duration),
                        resize: resizeTimelineOverview
                    )
                    .overlay {
                        AgentTimelineOverviewMarks(activity: editorStore.agentTimelineActivity,
                                                   revision: editorStore.timelineRevision, duration: duration)
                    }
                    .padding(.horizontal, TimelineAxis.inset)
                    .accessibilityLabel("时间线总览")
                    .accessibilityValue(String(format: appLocalized("当前缩放 %@ 倍"), String(format: "%.1f", settledZoom)))
                    .help(appLocalized("拖动中间平移，拖动两端缩放，双击全览，按住 ⌥ 拖动定位播放头"))
                }
            }
            .frame(height: timelineOverviewHeight)
            .overlay(alignment: .top) { Rectangle().fill(EditorTheme.chrome(0.065)).frame(height: 0.5) }
            .background { Color.clear.contentShape(Rectangle()).onTapGesture { clearTimelineSelection() } }

        }
        }
        .transaction(value: timelineLabelsCollapsed) { $0.animation = nil }
        .frame(height: timelineHeight)
        .overlay(alignment: .top) {
            if let notice = attributeNotice {
                Text(notice.text)
                    .font(EditorTypography.caption)
                    .foregroundStyle(EditorTheme.primaryText)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 5).allowsHitTesting(false)
                    .task(id: notice.id) {
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled, attributeNotice?.id == notice.id { attributeNotice = nil }
                    }
            }
        }
        .onChange(of: preferredPanelHeight, initial: true) { _, height in
            // Live window resizing must follow the pointer, without repeatedly
            // starting the track-expansion animation or disabling gestures.
            // A temporary drop row must not invoke the parent's animated
            // workspace reflow, which disables timeline hit testing for 320 ms.
            let animate = lastHeightReportLayout == layout && !timelineMediaDragActive
            lastHeightReportLayout = layout
            onPreferredHeightChange(height, animate)
        }
        // The floating island beneath supplies the lit material.
        // The parent freezes the preview raster during workspace reflow; the
        // timeline may animate its layout without issuing intermediate renders.
        .onChange(of: editorStore.timelineRevision) { _, _ in
            (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection()
            // A ripple edit can remove the SwiftUI view that owned the current
            // mouse sequence before `onEnded` arrives. End every local gesture
            // together with the structural timeline change; otherwise a dead
            // zoom/motion ID can continue intercepting the next drag.
            recoverAbandonedTimelineGesture()
            // 媒体重建会置换传输层与输出端点，悬浮预览的所指时刻随之失效。
            playbackController.endHoverPreview()
            let reconciledSelection = EditorTimelineSelectionPresentation.reconcilingSelection(
                editorStore.selection, in: editorStore.project.timeline
            )
            if reconciledSelection != editorStore.selection {
                editorStore.selection = reconciledSelection
            }
            let timeline = editorStore.project.timeline
            if let rangeAnchor,
               EditorTimelineSelectionPresentation.reconcilingSelection(rangeAnchor, in: timeline) != rangeAnchor {
                self.rangeAnchor = nil
            }
            if let hoveredOverlaySelection,
               EditorTimelineSelectionPresentation.reconcilingSelection(hoveredOverlaySelection, in: timeline) != hoveredOverlaySelection {
                self.hoveredOverlaySelection = nil
            }
            if let hoveredPrimarySegmentID,
               EditorTimelineSelectionPresentation.reconcilingSelection(.primarySegment(hoveredPrimarySegmentID), in: timeline)
                != .primarySegment(hoveredPrimarySegmentID) {
                self.hoveredPrimarySegmentID = nil
            }
            if let hoveredZoomID,
               !editorStore.project.zoomAnimations.contains(where: { $0.id == hoveredZoomID }) {
                self.hoveredZoomID = nil
            }
            if let hoveredMotionClip {
                let stillExists: Bool
                switch hoveredMotionClip.track {
                case .screen:
                    stillExists = editorStore.project.timeline.screenMotionClips.contains {
                        $0.id == hoveredMotionClip.id
                    }
                case .camera:
                    stillExists = editorStore.project.timeline.cameraMotionClips.contains {
                        $0.id == hoveredMotionClip.id
                    }
                }
                if !stillExists { self.hoveredMotionClip = nil }
            }
        }
        .background {
            EditorViewScope {
                Color.clear.onChange(of: editorStore.interaction?.id) { _, id in
                    if let owned = timelineInteractionID, owned != id { cancelActiveTimelineGesture() }
                }
            }
        }
        .background {
            EditorSelectionObserver(store: editorStore) { _, selection in handleTimelineSelection(selection) }
        }
        // The inspector's multi-select page ("3 个柔化") reads the group.
        // Defer publishing onto `editorStore.groupSelection` until marquee ends
        // so sweeping across 50 clips does not rebuild the whole EditorView per clip.
        .background {
            EditorViewScope {
                Color.clear.onChange(of: inspectorGroup, initial: true) { _, group in
                    guard !marqueeModel.isActive else { return }
                    if editorStore.groupSelection != group { editorStore.groupSelection = group }
                }
            }
        }
        .onChange(of: selectedCameraSyncAnchorID) { old, new in
            if old != nil, new == nil {
                cameraSyncAnchorDrag = nil
                playbackController.cancelCameraSyncAudition()
            }
        }
        .onChange(of: cameraSyncAnchors) { _, anchors in
            guard let selectedCameraSyncAnchorID,
                  anchors.contains(where: { $0.id == selectedCameraSyncAnchorID }) else {
                self.selectedCameraSyncAnchorID = nil
                cameraSyncAnchorDrag = nil
                return
            }
        }
        .onChange(of: isCameraSyncEditing) { _, isEditing in
            if !isEditing { dismissCameraSyncSelection() }
        }
        .onChange(of: isSnappingEnabled) { _, _ in timelineSnap.reset() }
        .onChange(of: isHoverPreviewEnabled) { _, isEnabled in
            hoverPreviewGate.isEnabled = isEnabled
            if !isEnabled {
                playbackController.endHoverPreview()
            }
        }
        .onReceive(editorStore.trackReveal) { revealTimelineTracks([$0]) }
        .onReceive(
            NotificationCenter.default.publisher(for: .editorWillTogglePlaybackFromSpace)
        ) { notification in
            guard let controller = notification.object as? EditorPlaybackController,
                  controller === playbackController,
                  selectedCameraSyncAnchorID != nil
                    || playbackController.cameraSyncAuditionIsActive else { return }
            dismissCameraSyncSelection()
        }
        .onAppear(perform: installDeleteKeyMonitor)
        .onAppear(perform: installHoverTrackingMonitor)
        .onAppear(perform: installModifierFlagsMonitor)
        .onAppear(perform: installPrimarySegmentDragCompletionMonitors)
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
        ) { _ in
            persistTimelineZoomImmediately()
            // A drag released over another app may not produce a SwiftUI drop
            // callback. Losing application focus is nevertheless a terminal
            // drag outcome and must clear the transient source state.
            endPrimarySegmentDrag()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            persistTimelineZoomImmediately()
        }
        .onChange(of: windowDeactivationRevision) { _, _ in
            (timelineScrollView?.documentView as? NativeTimelineDocument)?.setSliderEditing(false)
            // EDT-015/016: store-owned drafts were already cancelled at this
            // boundary, but the timeline's own drag and sync states were not.
            // End them together so no marker remains focused and no segment
            // stays dimmed after a notification or sibling panel takes key.
            cancelActiveTimelineGesture()
            dismissCameraSyncSelection()
            playbackController.endHoverPreview()
        }
        .task(id: audioWaveformSourceKey) {
            await loadAudioWaveforms()
        }
        .task(id: mediaRequest) {
            await refreshTimelineFiles()
        }
        .task(id: timelineFiles?.insertedAudio) {
            await loadInsertedWaveforms()
        }
        .task(id: usesWaveformClips) {
            // Persist only the settled preference; rapid reversals stay local to the timeline.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            UserDefaults.standard.set(usesWaveformClips, forKey: "cn.laogou.dogsc.editor.waveform-clips")
        }
        .onDisappear {
            playbackController.voiceover.finish(keep: false)
            visualTransferTask?.cancel()
            clipPasteTask?.cancel()
            editorStore.groupSelection = []
            multiSelection = []
            selectedCameraSyncAnchorID = nil
            UserDefaults.standard.set(usesWaveformClips, forKey: "cn.laogou.dogsc.editor.waveform-clips")
            (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection()
            persistTimelineZoomImmediately()
            cancelActiveTimelineGesture()
            endPrimarySegmentDrag()
            playbackController.cancelCameraSyncAudition()
            timelineZoomInputCoalescer.cancel()
            removeDeleteKeyMonitor()
            removeHoverTrackingMonitor()
            removeModifierFlagsMonitor()
            removePrimarySegmentDragCompletionMonitors()
            removeTimelineBoundsObservation()
            playbackController.endHoverPreview()
        }
    }
}
