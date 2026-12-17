import AppKit
import RecorderCore

/// The mutable edit, undo and selection still belong to the regular document.
/// Until mouse-up the exact projected timeline is rendered in the viewport.
/// The ruler, track headers and pointer stay in their original coordinates.
@MainActor
final class TimelineReorderProjection: NSObject {
    private let original: TimelineScaleScene
    private let positions: [UUID: Int]
    private let view: TimelineScaleProjection
    private let cache = EditorTimelineDerivedPresentationCache()
    private weak var document: NativeTimelineDocument?

    init?(scroll: NSScrollView?, id: UUID, scene: @autoclosure () -> TimelineScaleScene) {
        guard let scroll, let document = scroll.documentView as? NativeTimelineDocument,
              !document.isProjecting, !scroll.documentVisibleRect.isEmpty else { return nil }
        original = scene()
        positions = cache.primaryIndex(for: original.segments).positions
        let flow = TimelineReflow(segments: original.segments, moving: id, animated: !RecorderMotion.reduces)
        view = TimelineScaleProjection(scene: original, reflow: flow)
        self.document = document
        super.init()
        document.addSubview(view)
        moved()
        document.host.alphaValue = 0
        NotificationCenter.default.addObserver(self, selector: #selector(moved),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    }

    @objc private func moved() {
        guard let document, let scroll = document.enclosingScrollView else { return }
        let frame = scroll.documentVisibleRect
        view.update(viewport: frame, mediaWidth: document.mediaWidth, origin: document.mediaInset - frame.minX)
    }

    func apply(_ draft: PrimarySegmentReorderDraft, timeline: ProjectTimeline,
               store: EditorStore, durations: [UUID: TimeInterval]) {
        var scene = original
        scene.segments = draft.segments
        let duration = scene.layout.duration
        scene.zoom = cache.zoomSegments(animations: timeline.zoomClips, duration: duration)
        scene.profiles = cache.zoomProfiles
        scene.screen = cache.screenMotionClips(clips: timeline.screenMotionClips, duration: duration)
        scene.camera = cache.cameraMotionClips(clips: timeline.cameraMotionClips, duration: duration)
        if !scene.markers.isEmpty,
           let map = try? TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: durations) {
            scene.markers = cache.recordingMarkers(store.project.recordingMarkers, map: map).map(\.outputTime)
        }

        // Overlapping audio or captions can temporarily require an extra row.
        // Fit them into the old lane until release so the grip never jumps.
        for (index, track) in original.layout.tracks.enumerated() {
            guard case let .post(lane) = track.kind else { continue }
            let rows = cache.laneRows(lane, for: store, reordering: timeline)
            let pitch = track.rowHeight * min(1, CGFloat(max(1, track.rows.count)) / CGFloat(max(1, rows.count)))
            scene.layout.tracks[index] = .init(kind: track.kind, top: track.top, rowHeight: pitch, rows: rows)
        }
        let positions = self.positions, labels = original.label
        scene.label = { index in labels(positions[draft.segments[index].id] ?? index) }
        view.reorder(scene)
    }

    func end() {
        NotificationCenter.default.removeObserver(self)
        if let document, !document.isProjecting { document.host.alphaValue = 1 }
        view.removeFromSuperview()
        document = nil
    }
}
