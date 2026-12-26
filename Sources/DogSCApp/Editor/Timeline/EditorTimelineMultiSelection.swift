import AppKit
import Observation
import RecorderCore
import SwiftUI

/// EDT-055: a rubber-band selection drawn on empty timeline space. Only the
/// box layer observes it, so moving the pointer never re-renders the whole
/// timeline; clip rectangles are captured once when the drag begins.
@MainActor
@Observable
final class TimelineMarqueeModel {
    struct Target {
        let rect: CGRect
        let item: EditorSelection?
        let primary: UUID?
    }

    static func rowSpan(from anchor: EditorSelection, through target: EditorSelection,
                        targets: [Target]) -> Set<EditorSelection>? {
        guard let row = targets.first(where: { $0.item == anchor })?.rect.minY else { return nil }
        let order = targets.filter { $0.rect.minY == row }
            .sorted { $0.rect.minX < $1.rect.minX }.compactMap(\.item)
        return EditorRangeSelection.span(from: anchor, through: target, in: order)
    }

    private(set) var rect: CGRect?
    struct Origin {
        let id = UUID()
        let revision: UInt64
        let items: Set<EditorSelection>
        let primary: Set<UUID>
    }
    @ObservationIgnored private(set) var origin: Origin?
    var isActive: Bool { origin != nil }
    @ObservationIgnored private var start: CGPoint = .zero
    @ObservationIgnored private(set) var baseItems: Set<EditorSelection> = []
    @ObservationIgnored private(set) var basePrimary: Set<UUID> = []
    @ObservationIgnored private var targets: [Target] = []
    @ObservationIgnored private var lastHit: (items: Set<EditorSelection>, primary: Set<UUID>)?

    func begin(at point: CGPoint, origin: Origin, baseItems: Set<EditorSelection>, basePrimary: Set<UUID>, targets: [Target]) {
        self.origin = origin
        start = point
        self.baseItems = baseItems
        self.basePrimary = basePrimary
        self.targets = targets
        lastHit = nil
    }

    /// Moves the box; returns the new hit sets only when they changed.
    func update(to point: CGPoint) -> (items: Set<EditorSelection>, primary: Set<UUID>)? {
        let box = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                         width: max(abs(point.x - start.x), 1), height: max(abs(point.y - start.y), 1))
        rect = box
        var items = baseItems, primary = basePrimary
        for target in targets where target.rect.intersects(box) {
            if let item = target.item { items.insert(item) }
            if let id = target.primary { primary.insert(id) }
        }
        if let lastHit, lastHit.items == items, lastHit.primary == primary { return nil }
        lastHit = (items, primary)
        return (items, primary)
    }

    func end() {
        origin = nil
        baseItems = []
        basePrimary = []
        rect = nil
        targets = []
        lastHit = nil
    }
}

private struct TimelineMarqueeLayer: View {
    let model: TimelineMarqueeModel

    var body: some View {
        if let rect = model.rect, rect.width > 1 || rect.height > 1 {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(EditorTheme.selectionTint.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(EditorTheme.selectionTint.opacity(0.6), lineWidth: 1))
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
        }
    }
}

/// Hit area made of a row's clips only, so empty space passes through.
struct TimelineClipsShape: Shape {
    let ranges: [ClosedRange<CGFloat>]
    var grip: CGRect?

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if let grip, grip.width < TimelineTrimGrip.minimumInsideWidth {
            let height = TimelineTrimGrip.outsideHeight(rect.height)
            path.addRect(CGRect(x: grip.minX - TimelineTrimGrip.outsideWidth, y: rect.midY - height / 2,
                                width: grip.width + 2 * TimelineTrimGrip.outsideWidth, height: height))
        }
        for range in ranges {
            path.addRect(CGRect(x: range.lowerBound, y: rect.minY,
                                width: max(range.upperBound - range.lowerBound, 3), height: rect.height))
        }
        return path
    }
}

extension EditorTimelineView {
    /// Clips that can join a group selection (primary segments keep their own set).
    static func isGroupSelectable(_ selection: EditorSelection) -> Bool {
        EditorTimelineSplitTarget(selection: selection) != nil
    }

    /// Everything selected together, primary segments included.
    var groupSelectionCount: Int {
        multiSelection.count + (multiSelection.isEmpty && selectedPrimarySegmentIDs.count <= 1 ? 0 : selectedPrimarySegmentIDs.count)
    }

    var itemsForExtendingSelection: Set<EditorSelection> {
        if multiSelection.isEmpty, let current = editorStore.selection, Self.isGroupSelectable(current) {
            return [current]
        }
        return multiSelection
    }

    // Motion and zoom begin a preview edit on mouse-down. Remember the
    // pre-press selection so a click can still toggle the hit clip on mouse-up.
    func captureEffectPressSelection() {
        effectGripClickTarget = nil
        let modifiers = timelinePressModifiers
        let items = itemsForExtendingSelection
        if items.count == 1 { rangeAnchor = items.first }
        effectPressSelection = modifiers.intersection([.shift, .command]).isEmpty
            ? nil : (items, selectedPrimarySegmentIDs, modifiers)
    }

    func finishEffectClick(_ selection: EditorSelection) {
        if let press = effectPressSelection {
            selectedPrimarySegmentIDs = press.primary
            toggleInMultiSelection(selection, modifiers: press.modifiers, startingWith: press.items)
        } else {
            activateTimelineSelection(selection, extendingWith: [])
        }
    }

    /// Only the clicked row has a linear order. Never select intervening
    /// clips from an unrelated track just because their times overlap.
    func toggleInMultiSelection(_ selection: EditorSelection, modifiers: NSEvent.ModifierFlags,
                                startingWith base: Set<EditorSelection>? = nil) {
        var items = base ?? itemsForExtendingSelection
        if modifiers.contains(.shift) {
            let start = rangeAnchor.flatMap { items.contains($0) ? $0 : nil }
                ?? items.min { startTime(of: $0) < startTime(of: $1) }
            if let start, let span = TimelineMarqueeModel.rowSpan(from: start, through: selection,
                targets: marqueeTargets(width: timelineContentWidth, duration: timelineDuration)) {
                rangeAnchor = start
                if !modifiers.contains(.command) { selectedPrimarySegmentIDs = [] }
                multiSelection = modifiers.contains(.command) ? items.union(span) : span
                editorStore.selection = selection
                return
            }
        }
        rangeAnchor = selection
        if modifiers.contains(.command), items.contains(selection) {
            items.remove(selection)
            multiSelection = items
            editorStore.selection = items.first
                ?? selectedPrimarySegmentIDs.first.map(EditorSelection.primarySegment)
            return
        }
        items.insert(selection)
        multiSelection = items
        editorStore.selection = selection
    }

    // MARK: Marquee

    static func isTimelinePointerDrag(from start: CGPoint, to location: CGPoint) -> Bool {
        hypot(location.x - start.x, location.y - start.y) > 3
    }

    func timelineMarqueeGesture(
        width: CGFloat,
        duration: TimeInterval,
        onClick: ((CGPoint) -> Void)? = nil
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
            .onChanged { value in
                updateTimelineMarquee(from: value.startLocation, to: value.location,
                                      width: width, duration: duration)
            }
            .onEnded { value in
                finishTimelineBackgroundPress(from: value.startLocation, to: value.location,
                                              width: width, duration: duration, onClick: onClick)
            }
    }

    func updateTimelineMarquee(from start: CGPoint, to location: CGPoint, width: CGFloat, duration: TimeInterval,
                               extending: Bool? = nil) {
        if !marqueeModel.isActive {
            guard Self.isTimelinePointerDrag(from: start, to: location), beginTimelineGesture(.marquee) else { return }
            let additive = extending ?? !timelinePressModifiers.intersection([.shift, .command]).isEmpty
            let baseItems = additive ? itemsForExtendingSelection : []
            playbackController.pause(revealingPlayhead: false)
            playbackController.endHoverPreview()
            let origin = TimelineMarqueeModel.Origin(revision: editorStore.timelineRevision, items: multiSelection,
                                                    primary: selectedPrimarySegmentIDs)
            marqueeModel.begin(at: start, origin: origin, baseItems: baseItems,
                               basePrimary: additive ? selectedPrimarySegmentIDs : [],
                               targets: marqueeTargets(width: width, duration: duration))
        }
        guard let id = marqueeModel.origin?.id else { return }
        EditorDragFrameCoalescer.shared.submit {
            guard marqueeModel.origin?.id == id, let hit = marqueeModel.update(to: location) else { return }
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                multiSelection = hit.items
                selectedPrimarySegmentIDs = hit.primary
            }
        }
    }

    func finishTimelineBackgroundPress(
        from start: CGPoint, to location: CGPoint, width: CGFloat, duration: TimeInterval,
        onClick: ((CGPoint) -> Void)? = nil
    ) {
        if marqueeModel.isActive {
            EditorDragFrameCoalescer.shared.flush()
            if let hit = marqueeModel.update(to: location) {
                multiSelection = hit.items
                selectedPrimarySegmentIDs = hit.primary
            }
            finishTimelineMarquee()
            return
        }
        guard gestureOwnership.activeIntent == nil, !Self.isTimelinePointerDrag(from: start, to: location) else { return }
        if let onClick {
            onClick(location)
        } else if timelinePressModifiers.intersection([.shift, .command]).isEmpty, width > 0, duration > 0 {
            clearTimelineSelection()
            seekTimeline(to: TimeInterval(location.x / width) * duration)
        }
    }

    /// Publish the same membership as the clipboard, without its single-focus
    /// fallback. A single picture clip keeps its normal inspector.
    var inspectorGroup: Set<EditorSelection> {
        if multiSelection.isEmpty && selectedPrimarySegmentIDs.count <= 1 { return [] }
        return multiSelection.union(selectedPrimarySegmentIDs.lazy.map(EditorSelection.primarySegment))
    }

    func cancelTimelineMarquee() {
        guard let origin = marqueeModel.origin else { return }
        // The focus and inspector were never published during the sweep.
        // Do not put removed IDs back after an intervening structural edit.
        if origin.revision == editorStore.timelineRevision {
            multiSelection = origin.items
            selectedPrimarySegmentIDs = origin.primary
        }
        marqueeModel.end()
        endTimelineGesture(.marquee)
    }

    func finishTimelineMarquee() {
        guard marqueeModel.isActive else { return }
        if editorStore.groupSelection != inspectorGroup {
            editorStore.groupSelection = inspectorGroup
        }
        if let first = timelineMap?.segments.first(where: { selectedPrimarySegmentIDs.contains($0.id) }) {
            editorStore.selection = .primarySegment(first.id)
        } else {
            editorStore.selection = multiSelection.min { startTime(of: $0) < startTime(of: $1) }
        }
        rangeAnchor = editorStore.selection
        marqueeModel.end()
        endTimelineGesture(.marquee)
    }

    func timelineMarqueeOverlay() -> some View {
        TimelineMarqueeLayer(model: marqueeModel).allowsHitTesting(false)
    }

    private func startTime(of selection: EditorSelection) -> TimeInterval {
        let timeline = editorStore.project.timeline
        return switch selection {
        case let .zoom(id): timeline.zoomClips.first { $0.id == id }?.startTime ?? 0
        case let .screenMotion(id): timeline.screenMotionClips.first { $0.id == id }?.timing.startTime ?? 0
        case let .cameraMotion(id): timeline.cameraMotionClips.first { $0.id == id }?.timing.startTime ?? 0
        default: overlayTimelineClips.first { $0.kind.selection(id: $0.id) == selection }?.timing.startTime ?? 0
        }
    }

    /// Every selectable clip's rectangle in timeline document coordinates.
    func marqueeTargets(width: CGFloat, duration: TimeInterval) -> [TimelineMarqueeModel.Target] {
        guard width > 0, duration > 0 else { return [] }
        let scale = width / duration
        let layout = agentTimelineLayout(duration: duration, width: width)
        let locks = editorStore.trackLocks.tracks
        let timeline = editorStore.project.timeline
        var targets: [TimelineMarqueeModel.Target] = []
        func append(_ selection: EditorSelection, _ start: TimeInterval, _ end: TimeInterval,
                    top: CGFloat, height: CGFloat) {
            let box = CGRect(x: start * scale, y: top, width: (end - start) * scale, height: height)
            let face = EditorTimelineClipGeometry.selectableFace(box, selection: selection)
            if case let .primarySegment(id) = selection {
                targets.append(.init(rect: face, item: nil, primary: id))
            } else {
                targets.append(.init(rect: face, item: selection, primary: nil))
            }
        }
        if !locks.contains(.primary) {
            let inset = EditorTimelineClipGeometry.pictureInset
            for segment in layout.primarySegments {
                append(.primarySegment(segment.id), segment.outputStart, segment.outputEnd,
                       top: layout.primaryTop + inset, height: layout.primaryHeight - inset * 2)
            }
        }
        for track in layout.tracks {
            let inset = TimelineRowMetrics.inset(for: track.rowHeight)
            let top = track.top + inset, height = track.rowHeight - 2 * inset
            switch track.kind {
            case .post(let lane):
                guard let lock = TimelineTrackLock(lane), !locks.contains(lock) else { continue }
                for (row, clips) in track.rows.enumerated() {
                    for clip in clips {
                        append(clip.kind.selection(id: clip.id), clip.timing.startTime, clip.timing.endTime,
                               top: top + CGFloat(row) * track.rowHeight, height: height)
                    }
                }
            case .zoom where !locks.contains(.zoom):
                for clip in timeline.zoomClips {
                    append(.zoom(clip.id), clip.startTime, clip.endTime, top: top, height: height)
                }
            case .screenMotion where !locks.contains(.screenMotion):
                for clip in timeline.screenMotionClips {
                    append(.screenMotion(clip.id), clip.timing.startTime, clip.timing.endTime, top: top, height: height)
                }
            case .cameraMotion where !locks.contains(.cameraMotion):
                for clip in timeline.cameraMotionClips {
                    append(.cameraMotion(clip.id), clip.timing.startTime, clip.timing.endTime, top: top, height: height)
                }
            default: continue
            }
        }
        return targets
    }

    // MARK: Group edits

    /// Start timings of the other selected added-material clips.
    func groupOverlayTimings(excluding dragged: EditorSelection) -> [EditorSelection: OverlayTiming] {
        var result: [EditorSelection: OverlayTiming] = [:]
        for clip in overlayTimelineClips {
            let selection = clip.kind.selection(id: clip.id)
            if selection != dragged, multiSelection.contains(selection) { result[selection] = clip.timing }
        }
        return result
    }

    static func setOverlayTiming(_ timing: OverlayTiming, of selection: EditorSelection, in timeline: inout ProjectTimeline) {
        switch selection {
        case let .screenEffect(id): if let i = timeline.screenEffectClips.firstIndex(where: { $0.id == id }) { timeline.screenEffectClips[i].timing = timing }
        case let .mosaic(id): if let i = timeline.mosaicClips.firstIndex(where: { $0.id == id }) { timeline.mosaicClips[i].timing = timing }
        case let .sticker(id): if let i = timeline.stickerClips.firstIndex(where: { $0.id == id }) { timeline.stickerClips[i].timing = timing }
        case let .animation(id): if let i = timeline.animationClips.firstIndex(where: { $0.id == id }) { timeline.animationClips[i].timing = timing }
        case let .audioClip(id): if let i = timeline.audioClips.firstIndex(where: { $0.id == id }) { timeline.audioClips[i].timing = timing }
        case let .subtitle(id): if let i = timeline.subtitleCues.firstIndex(where: { $0.id == id }) { timeline.subtitleCues[i].timing = timing }
        case let .videoClip(id): if let i = timeline.videoClips.firstIndex(where: { $0.id == id }) { timeline.videoClips[i].timing = timing }
        default: break
        }
    }

    /// Deletes everything selected as one undo step. Effects go first, then
    /// primary segments ripple out one by one (at least one always stays).
    func removeGroupSelection() {
        let items = multiSelection
        let primary = selectedPrimarySegmentIDs
        editorStore.cancelInteraction()
        do {
            let timeline = try removingSelection(items: items, primary: primary, keepLast: true)
            try editorStore.replaceTimeline(with: timeline, actionName: appLocalized("删除所选"))
            clearTimelineSelection()
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Delete retains a final primary clip. Cut must remove the entire
    /// copied selection or leave both the timeline and clipboard untouched.
    func removingSelection(items: Set<EditorSelection>, primary: Set<UUID>, keepLast: Bool) throws -> ProjectTimeline {
        try Self.removingSelection(items: items, primary: primary, keepLast: keepLast,
                                   from: editorStore.project, sourceDurations: sourceDurations)
    }

    static func removingSelection(items: Set<EditorSelection>, primary: Set<UUID>, keepLast: Bool,
                                  from project: RecorderProject, sourceDurations: [UUID: TimeInterval]) throws -> ProjectTimeline {
        var timeline = project.timeline
        let defaultReturn = project.motion.defaultZoomTransitionDuration
        var zoomIDs = Set<UUID>()
        var screenMotionIDs = Set<UUID>()
        var cameraMotionIDs = Set<UUID>()
        var effectIDs = Set<UUID>()
        var mosaicIDs = Set<UUID>()
        var stickerIDs = Set<UUID>()
        var animationIDs = Set<UUID>()
        var audioIDs = Set<UUID>()
        var subtitleIDs = Set<UUID>()
        var videoIDs = Set<UUID>()
        for item in items {
            switch item {
            case let .zoom(id): zoomIDs.insert(id)
            case let .screenMotion(id): screenMotionIDs.insert(id)
            case let .cameraMotion(id): cameraMotionIDs.insert(id)
            case let .screenEffect(id): effectIDs.insert(id)
            case let .mosaic(id): mosaicIDs.insert(id)
            case let .sticker(id): stickerIDs.insert(id)
            case let .animation(id): animationIDs.insert(id)
            case let .audioClip(id): audioIDs.insert(id)
            case let .subtitle(id): subtitleIDs.insert(id)
            case let .videoClip(id): videoIDs.insert(id)
            default: break
            }
        }
        try timeline.removeMotionClips(zooms: zoomIDs, screens: screenMotionIDs, cameras: cameraMotionIDs,
                                       defaultReturn: defaultReturn)
        if !effectIDs.isEmpty { timeline.screenEffectClips.removeAll { effectIDs.contains($0.id) } }
        if !mosaicIDs.isEmpty { timeline.mosaicClips.removeAll { mosaicIDs.contains($0.id) } }
        if !stickerIDs.isEmpty { timeline.stickerClips.removeAll { stickerIDs.contains($0.id) } }
        if !animationIDs.isEmpty { timeline.animationClips.removeAll { animationIDs.contains($0.id) } }
        if !audioIDs.isEmpty { timeline.audioClips.removeAll { audioIDs.contains($0.id) } }
        if !subtitleIDs.isEmpty { timeline.subtitleCues.removeAll { subtitleIDs.contains($0.id) } }
        if !videoIDs.isEmpty { timeline.videoClips.removeAll { videoIDs.contains($0.id) } }
        if !primary.isEmpty {
            let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: sourceDurations)
            let removable = map.segments.filter { primary.contains($0.id) }.map(\.id)
            guard primary.count == removable.count else { throw EditorClipPasteError.changedSelection }
            if !keepLast, removable.count == map.segments.count {
                throw ProjectTimelineEditingError.cannotRemoveFinalSegment
            }
            for id in removable.prefix(max(map.segments.count - 1, 0)) {
                timeline = try ProjectTimelineEditing.removePrimarySegment(
                    from: timeline, segmentID: id, sourceDurations: sourceDurations,
                    defaultTransitionDuration: defaultReturn)
            }
        }
        return timeline
    }
}
