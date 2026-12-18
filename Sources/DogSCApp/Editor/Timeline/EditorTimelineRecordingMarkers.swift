import AppKit
import RecorderCore
import SwiftUI

struct EditorRecordingMarker: Identifiable {
    let marker: RecordingMarker
    let outputTime: TimeInterval
    let segmentID: UUID
    var id: String { marker.id.uuidString + ":" + segmentID.uuidString }
    var label: String { String(format: appLocalized("标记 %d"), marker.number) }
    var timestamp: String {
        let value = max(Int((outputTime * 100).rounded(.down)), 0)
        return String(format: "%02d:%02d.%02d", value / 6000, (value / 100) % 60, value % 100)
    }
}

/// Editorial marks use the recording clock. A reused take shows the same
/// source mark at each occurrence. A retime changes only its ruler position.
struct RecordingMarkerTarget {
    let position: RecordingSourcePosition
    let current: UUID?

    init?(map: TimelineMap?, at time: TimeInterval, frameDuration: TimeInterval, marks: [EditorRecordingMarker]) {
        guard let map, map.outputDuration > 0 else { return nil }
        let t = EditorPlaybackClockPolicy.frameLookupTime(time, duration: map.outputDuration)
        guard let point = map.sourcePosition(atOutputTime: t) else { return nil }
        position = point
        current = marks.first {
            $0.segmentID == point.segmentID && abs($0.outputTime - t) <= frameDuration * 0.5 + 0.000_001
        }?.marker.id
    }

    @MainActor func toggle(in store: EditorStore) throws {
        try store.commitInteraction()
        var project = store.project
        if let current {
            project.recordingMarkers.removeAll { $0.id == current }
        } else {
            let last = project.recordingMarkers.map(\.number).max() ?? 0
            let number = last < Int.max ? last + 1 : project.recordingMarkers.count + 1
            project.recordingMarkers.append(RecordingMarker(sourceTime: position.time, number: number,
                sourceID: position.sourceID == RecordingSource.primaryID ? nil : position.sourceID))
        }
        try store.replaceProject(with: project, actionName: current == nil ? "添加录制标记" : "删除录制标记")
    }
}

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
            EditorMarkerListControl(markers: recordingMarkers,
                hasHidden: !editorStore.project.recordingMarkers.isEmpty,
                canMark: target != nil, isMarked: target?.current != nil,
                toggle: { toggleRecordingMarker(at: playbackTime) },
                seek: seekRecordingMarker, remove: removeRecordingMarker)
        }
    }

    @ViewBuilder func recordingMarkerRuler(width: CGFloat, duration: TimeInterval,
                                           visibleRange: ClosedRange<TimeInterval>) -> some View {
        if gestureOwnership.primaryEdgeID == nil && primaryReorderDraft == nil {
            let markers = recordingMarkers
            let indices = EditorTimelineViewportPresentation.visiblePointIndices(
                in: markers, timeRange: visibleRange, time: \.outputTime)
            ForEach(indices, id: \.self) { index in
                let item = markers[index]
                let left = CGFloat(item.outputTime / max(duration, 0.001)) * width - 9
                Button { seekRecordingMarker(item) } label: {
                    TimelineRecordingBookmarkShape()
                        .fill(EditorTheme.bodyText)
                        .frame(width: 8, height: 9)
                        .frame(width: 18, height: 18, alignment: .top)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TimelineRecordingBookmarkButtonStyle())
                .appKeyboardFocus(in: RoundedRectangle(cornerRadius: 4))
                .help(item.label + " · " + timelineTimestamp(item.outputTime))
                .accessibilityLabel(item.label)
                .accessibilityValue(timelineTimestamp(item.outputTime))
                // Keep the button for keyboard and VoiceOver activation.
                // Its pointer surface shares the ruler’s drag arbitration.
                .overlay {
                    NativeTimelineRulerInput { event, point in
                        handleRulerPointer(event, at: CGPoint(x: left + point.x, y: point.y),
                                           width: width, duration: duration, marker: item)
                    }.accessibilityHidden(true)
                }
                .contextMenu {
                    Button(appLocalized("跳转到标记")) { seekRecordingMarker(item) }
                    Button(appLocalized("删除录制标记"), role: .destructive) { removeRecordingMarker(item.marker.id) }
                }
                .offset(x: left)
            }
        }
    }

    func seekRecordingMarker(_ item: EditorRecordingMarker) {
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

    func removeRecordingMarker(_ id: UUID) {
        do {
            try editorStore.commitInteraction()
            var project = editorStore.project
            project.recordingMarkers.removeAll { $0.id == id }
            try editorStore.replaceProject(with: project, actionName: "删除录制标记")
        } catch { onError(error.localizedDescription) }
    }
}

/// A small ruler notch, not a toolbar button. The wider transparent hit area
/// remains easy to click; its colour and shape leave the time labels readable.
struct TimelineRecordingBookmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX + 1, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + 1), control: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - 3))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - 3))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + 1))
            path.addQuadCurve(to: CGPoint(x: rect.minX + 1, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
            path.closeSubpath()
        }
    }
}

private struct TimelineRecordingBookmarkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}
