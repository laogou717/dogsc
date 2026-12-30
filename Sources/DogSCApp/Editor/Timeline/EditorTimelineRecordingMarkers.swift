import AppKit
import RecorderCore
import SwiftUI

struct EditorRecordingMarker: Identifiable {
    let marker: RecordingMarker
    let outputTime: TimeInterval
    let segmentID: UUID
    var id: String { Self.occurrence(marker.id, in: segmentID) }
    static func occurrence(_ id: UUID, in segmentID: UUID) -> String {
        id.uuidString + ":" + segmentID.uuidString
    }
    let outputEnd: TimeInterval
    var range: ClosedRange<TimeInterval> { outputTime...outputEnd }

    static func snapPoints(_ markers: [Self], excluding moving: UUID? = nil) -> [TimeInterval] {
        var points = [TimeInterval]()
        for item in markers where item.marker.id != moving {
            points.append(item.outputTime)
            if item.outputEnd > item.outputTime { points.append(item.outputEnd) }
        }
        return points
    }

    init(marker: RecordingMarker, outputTime: TimeInterval, segmentID: UUID,
         limit: TimeInterval = .greatestFiniteMagnitude) {
        self.marker = marker
        self.outputTime = outputTime
        self.segmentID = segmentID
        outputEnd = max(outputTime, min(outputTime + (marker.duration ?? 0), limit))
    }

    /// The ruler and both AI clients use the same occurrences, in output order.
    /// A reused recording can present one mark on more than one segment.
    static func mapped(_ markers: [RecordingMarker], in map: TimelineMap) -> [Self] {
        var items = [Self]()
        for marker in markers {
            for position in map.outputPositions(for: marker) {
                items.append(Self(marker: marker, outputTime: position.time, segmentID: position.segmentID,
                                  limit: map.outputDuration))
            }
        }
        items.sort { a, b in a.outputTime == b.outputTime ? a.marker.number < b.marker.number : a.outputTime < b.outputTime }
        return items
    }

    /// A live drag is purely visual until mouse-up. Preserve the button
    /// identity across cuts, even when the destination clock changes.
    init(previewing item: Self, range: ClosedRange<TimeInterval>) {
        marker = item.marker
        segmentID = item.segmentID
        outputTime = range.lowerBound
        outputEnd = range.upperBound
    }

    var label: String { marker.name ?? String(format: appLocalized("标记 %d"), marker.number) }
    // Names remain available to the marker list, accessibility and AI even
    // when a point is closed. Only an actual interval can carry ruler text.
    var rangeLabel: String? { outputEnd > outputTime ? label : nil }

    var timestamp: String {
        if outputEnd > outputTime { return Self.time(outputTime) + "–" + Self.time(outputEnd) }
        return Self.time(outputTime)
    }
    private static func time(_ time: TimeInterval) -> String {
        let value = max(Int((time * 100).rounded(.down)), 0)
        return String(format: "%02d:%02d.%02d", value / 6000, (value / 100) % 60, value % 100)
    }
}

/// The ruler addresses both recordings and inserted main-track media.
/// Resolve only the start. The range length stays on the output clock.
struct RecordingMarkerTarget {
    private let segment: ResolvedRecordingSegment
    var segmentID: UUID { segment.id }
    private let sourceTime: TimeInterval
    let current: UUID?

    init?(map: TimelineMap?, at time: TimeInterval, frameDuration: TimeInterval, marks: [EditorRecordingMarker]) {
        guard let map, map.outputDuration > 0 else { return nil }
        let t = EditorPlaybackClockPolicy.frameLookupTime(time, duration: map.outputDuration)
        guard let segment = map.segment(atOutputTime: t) else { return nil }
        self.segment = segment
        sourceTime = segment.sourceStart + max(t - segment.outputStart, 0) * segment.playbackRate
        current = marks.first {
            $0.segmentID == segment.id && abs($0.outputTime - t) <= frameDuration * 0.5 + 0.000_001
        }?.marker.id
    }

    func marker(id: UUID = UUID(), number: Int, duration: TimeInterval? = nil, name: String? = nil) -> RecordingMarker {
        RecordingMarker(id: id, sourceTime: sourceTime, number: number,
                        sourceID: segment.sourceID == RecordingSource.primaryID ? nil : segment.sourceID,
                        duration: duration, name: name, insertedSourceID: segment.insertedMarkerSourceID)
    }

    func newMarker(in project: RecorderProject, duration: TimeInterval? = nil, name: String? = nil) -> RecordingMarker {
        let last = project.recordingMarkers.map(\.number).max() ?? 0
        let number = last < Int.max ? last + 1 : project.recordingMarkers.count + 1
        return marker(number: number, duration: duration, name: name)
    }

    @MainActor func toggle(in store: EditorStore) throws {
        try store.commitInteraction()
        var project = store.project
        if let current {
            project.recordingMarkers.removeAll { $0.id == current }
        } else {
            project.recordingMarkers.append(newMarker(in: project))
        }
        try store.replaceProject(with: project, actionName: current == nil ? "添加录制标记" : "删除录制标记")
    }
}

#if !DOGSC_HEADLESS_ONLY
extension EditorTimelineView {
    var recordingMarkers: [EditorRecordingMarker] {
        guard let timelineMap else { return [] }
        return derivedPresentationCache.recordingMarkers(editorStore.project.recordingMarkers, map: timelineMap)
    }

    private func markerTarget(at time: TimeInterval) -> RecordingMarkerTarget? {
        RecordingMarkerTarget(map: timelineMap, at: time, frameDuration: timelineFrameDuration, marks: recordingMarkers)
    }

    func toggleRecordingMarker(at time: TimeInterval) {
        guard gestureOwnership.activeIntent == nil, let target = markerTarget(at: time) else { return }
        do { try target.toggle(in: editorStore) }
        catch { onError(error.localizedDescription) }
    }

    var recordingMarkerMenu: some View {
        EditorViewScope {
            // Keep time reads out of the timeline's view hierarchy during playback.
            let _ = restingClock.time
            let target = markerTarget(at: playbackTime)
            EditorMarkerListControl(markerKey: editorStore.shortcuts[.marker], markers: recordingMarkers,
                hasHidden: !editorStore.project.recordingMarkers.isEmpty,
                canMark: target != nil, isMarked: target?.current != nil,
                toggle: { toggleRecordingMarker(at: playbackTime) },
                seek: seekRecordingMarker, remove: removeRecordingMarker, clearAll: clearAllRecordingMarkers)
        }
    }

    func rulerInput(width: CGFloat, duration: TimeInterval,
                    visibleRange: ClosedRange<TimeInterval>) -> some View {
        // A long range may span the entire viewport without a visible end.
        let show = gestureOwnership.primaryEdgeID == nil && primaryReorderDraft == nil
        let visible = show ? timelineMap.map {
            derivedPresentationCache.visibleMarkers(editorStore.project.recordingMarkers, map: $0,
                                                     within: visibleRange, draft: rulerPress?.markerDraft)
        } ?? [] : []
        return NativeTimelineRulerInput(
            markers: visible[...], scale: width / max(duration, 0.001), visibleTimeRange: visibleRange,
            optionHeld: isOptionHeld || rulerPress?.stretchesMarker == true,
            selected: editorStore.timelineMarkerSelection, dragging: rulerPress?.markerDraft?.id,
            onSeek: seekRecordingMarker, onRemove: { removeRecordingMarker($0.marker.id) },
            onClearAll: clearAllRecordingMarkers, onRename: renameRecordingMarker,
            addPreviewItems: addMarkerPreviewItems
        ) { event, point, marker in
            handleRulerPointer(event, at: TimelineAxis.mediaPoint(point), width: width, duration: duration,
                               marker: marker)
        }
        .onChange(of: selectedRecordingMarker?.id) { _, current in
            // Undo, trimming and agent edits may retire the selected occurrence.
            if current == nil { editorStore.timelineMarkerSelection = nil }
        }
    }

    /// Resolve against the whole edited timeline, not the playhead or the
    /// visible bucket. An edit can remove this occurrence but retain its source.
    var selectedRecordingMarker: EditorRecordingMarker? {
        guard let id = editorStore.timelineMarkerSelection else { return nil }
        return recordingMarkers.first { $0.id == id }
    }

    func selectRecordingMarker(_ item: EditorRecordingMarker) {
        guard editorStore.timelineMarkerSelection != item.id || editorStore.hasSelectedClips
                || editorStore.mediaLibraryHasKeyboardFocus else { return }
        clearTimelineSelection()
        editorStore.timelineMarkerSelection = item.id
    }

    func seekRecordingMarker(_ item: EditorRecordingMarker) {
        selectRecordingMarker(item)
        seekTimeline(to: item.outputTime)
        guard let scrollView = timelineScrollView else { return }
        let viewport = scrollView.documentVisibleRect
        let width = max(scrollView.documentView?.bounds.width ?? timelineContentWidth, viewport.width)
        let x = TimelineAxis.inset + CGFloat(item.outputTime / max(timelineDuration, 0.001)) * timelineContentWidth
        guard x < viewport.minX + 24 || x > viewport.maxX - 24 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: min(max(x - viewport.width * 0.4, 0), max(width - viewport.width, 0)),
                                                  y: viewport.minY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func clearAllRecordingMarkers() {
        guard !editorStore.project.recordingMarkers.isEmpty else { return }
        if rulerPress != nil { cancelActiveTimelineGesture() }
        do {
            try editorStore.commitInteraction()
            // The ruler can repeat a source marker or omit it after a trim.
            // Clear the project's originals in a single undoable change.
            var project = editorStore.project
            project.recordingMarkers.removeAll()
            try editorStore.replaceProject(with: project, actionName: appLocalized("清除所有标记"))
            editorStore.timelineMarkerSelection = nil
        } catch { onError(error.localizedDescription) }
    }

    func removeRecordingMarker(_ id: UUID) {
        do {
            try editorStore.commitInteraction()
            let selected = selectedRecordingMarker?.marker.id == id
            var project = editorStore.project
            project.recordingMarkers.removeAll { $0.id == id }
            try editorStore.replaceProject(with: project, actionName: "删除录制标记")
            if selected { editorStore.timelineMarkerSelection = nil }
        } catch { onError(error.localizedDescription) }
    }
}

/// A point is a single bookmark. Its two halves separate at their tips,
/// leaving the exact output interval (not the hit slop) for the caption.
/// Shared with the temporary scale and reorder projection.
struct TimelineMarkerStrip {
    static let height: CGFloat = 18
    static let hitRadius: CGFloat = 9
    static let half: CGFloat = 4
    static let bandInset: CGFloat = 2
    @MainActor static let font = NSFont.systemFont(ofSize: 11, weight: .medium)

    @MainActor static func measure(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    let start: CGFloat
    let end: CGFloat
    let rightLimit: CGFloat
    var isRange: Bool { end > start }
    var band: CGRect {
        CGRect(x: start, y: Self.bandInset, width: end - start, height: Self.height - 2 * Self.bandInset)
    }

    // Leave a grab zone in the middle even when zoomed far out.
    static func edgeHitWidth(span: CGFloat) -> CGFloat { min(6, max(0, span) / 3) }

    var caps: CGPath {
        let path = CGMutablePath()
        // One continuous outline for a point. Stroking the two closed
        // halves together would draw a seam through its empty center.
        if !isRange {
            let x = start, top = band.minY + 1, bottom = band.maxY - 1, r = Self.half
            path.move(to: CGPoint(x: x, y: bottom))
            path.addLine(to: CGPoint(x: x - r, y: bottom - 3))
            path.addLine(to: CGPoint(x: x - r, y: top + 3))
            path.addQuadCurve(to: CGPoint(x: x - r + 3, y: top), control: CGPoint(x: x - r, y: top))
            path.addLine(to: CGPoint(x: x + r - 3, y: top))
            path.addQuadCurve(to: CGPoint(x: x + r, y: top + 3), control: CGPoint(x: x + r, y: top))
            path.addLine(to: CGPoint(x: x + r, y: bottom - 3))
            path.closeSubpath()
            return path
        }
        for (tip, side): (CGFloat, CGFloat) in [(start, -1), (end, 1)] {
            let outer = tip + side * Self.half
            path.move(to: CGPoint(x: tip, y: band.minY))
            path.addLine(to: CGPoint(x: outer - 3 * side, y: band.minY))
            path.addQuadCurve(to: CGPoint(x: outer, y: band.minY + 3),
                              control: CGPoint(x: outer, y: band.minY))
            path.addLine(to: CGPoint(x: outer, y: band.maxY - 3))
            path.addLine(to: CGPoint(x: tip, y: band.maxY))
            path.closeSubpath()
        }
        return path
    }

    func glyph(filled: Bool) -> CGPath {
        let path = caps
        return filled ? path : path.copy(strokingWithWidth: 1.2, lineCap: .round, lineJoin: .round, miterLimit: 2)
    }

    // Clip to the visible interior and stop before the next handle. When
    // space runs out, never borrow the empty ruler on either side.
    func captionSpace(visible: ClosedRange<CGFloat>) -> CGRect? {
        let left = max(start, visible.lowerBound) + 3
        let right = min(end - 3, visible.upperBound - 3, rightLimit - 10)
        // At 11 pt this fits a character and a truncation mark, including
        // field padding, even on a two-second range at 15 points/second.
        guard right - left >= 24 else { return nil }
        return CGRect(x: left, y: band.minY, width: right - left, height: band.height)
    }

    func textRect(width: CGFloat, visible: ClosedRange<CGFloat>) -> CGRect {
        guard width > 0, let space = captionSpace(visible: visible) else { return .zero }
        // Match the borderless field editor's 2 pt side padding.
        let size = min(width, space.width - 4)
        return CGRect(x: space.midX - size / 2, y: space.minY, width: ceil(size) + 1, height: space.height)
    }
}
#endif
