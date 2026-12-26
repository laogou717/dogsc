import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

/// Output-lane geometry for one primary segment. A segment's source duration
/// is media time; every pointer and pixel decision on the edited timeline must
/// instead use its rate-adjusted output duration.
enum EditorPrimarySegmentGeometry {
    static func outputTime(
        in segment: ResolvedRecordingSegment,
        atFraction fraction: TimeInterval
    ) -> TimeInterval {
        let clampedFraction = min(max(fraction, 0), 1)
        return segment.outputStart + clampedFraction * segment.outputDuration
    }

}

struct EditorAudioWaveformSourceKey: Equatable {
    let source: EditorMediaInput?
    let sourceRange: MediaTimeRange?
    let microphone: EditorMediaInput?
    let microphoneRange: MediaTimeRange?
}

struct EditorDeferredMenuContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

extension EditorTimelineView {
    var primarySegmentJunctions: [EditorTimelineSegmentJunction] {
        guard let timelineMap else { return [] }
        return derivedPresentationCache.segmentJunctions(
            for: timelineMap, audio: editorStore.project.timeline.primarySegmentAudioOverrides
        )
    }

    var primaryLeadingGap: EditorTimelineLeadingGap? {
        guard let timelineMap else { return nil }
        return EditorPrimaryTimelinePresentation.leadingGap(from: timelineMap)
    }

    var primaryTrailingGap: EditorTimelineTrailingGap? {
        guard let timelineMap else { return nil }
        return EditorPrimaryTimelinePresentation.trailingGap(from: timelineMap)
    }

    @ViewBuilder
    func primarySegmentContextMenu(segment: ResolvedRecordingSegment) -> some View {
        clipClipboardMenu(for: .primarySegment(segment.id))
        Button {
            playbackController.pause(revealingPlayhead: false)
            placePrimaryVisualOnOverlay(segment.id, at: segment.outputStart, target: .newLayer, copy: true)
        } label: {
            EditorSymbolLabel("复制到画面叠加", systemImage: "rectangle.on.rectangle")
        }
        .disabled(visualTransferTask != nil)
        .help(appLocalized("保留主轨片段，在相同时间创建静音副本"))
        videoAudioMenu(for: .primarySegment(segment.id))
        Divider()
        Button {
            guard canSplitPrimarySegment(segment) else { return }
            splitPrimarySegmentAtPlayhead()
        } label: {
            EditorSymbolLabel("在播放头处分割", systemImage: "scissors")
        }
        .keyboardShortcut(editorStore.shortcuts[.split].shortcut)
        .disabled(!canSplitPrimarySegment(segment))

        Divider()

        timelinePlaybackRateMenu(currentRate: segment.playbackRate, isOverlay: false) { rate in
            setPrimarySegmentPlaybackRate(segment.id, rate: rate)
        }

        Divider()

        Button {
            rippleTrimPrimarySegment(.left, id: segment.id)
        } label: {
            EditorSymbolLabel("波纹删除播放头之前", systemImage: "delete.left")
        }
        .keyboardShortcut(editorStore.shortcuts[.trimBefore].shortcut)
        .disabled(primaryRippleCandidate(.left)?.id != segment.id)

        Button {
            rippleTrimPrimarySegment(.right, id: segment.id)
        } label: {
            EditorSymbolLabel("波纹删除播放头之后", systemImage: "delete.right")
        }
        .keyboardShortcut(editorStore.shortcuts[.trimAfter].shortcut)
        .disabled(primaryRippleCandidate(.right)?.id != segment.id)

        let previousJunction = primarySegmentJunctions.first(where: { $0.nextSegmentID == segment.id })
        let nextJunction = primarySegmentJunctions.first(where: { $0.previousSegmentID == segment.id })
        let isFirstSegment = segment.id == primaryDisplaySegments.first?.id
        let isLastSegment = segment.id == primaryDisplaySegments.last?.id

        if previousJunction != nil || nextJunction != nil || (isFirstSegment && primaryLeadingGap != nil) || (isLastSegment && primaryTrailingGap != nil) {
            Divider()

            if isFirstSegment, let gap = primaryLeadingGap {
                Button {
                    restorePrimaryLeadingGap()
                } label: {
                    EditorSymbolLabel(String(format: appLocalized("还原开头剪辑（已剪 %@）"), timelineTimestamp(gap.removedDuration)), systemImage: "arrow.uturn.backward")
                }
            }

            if let junction = previousJunction {
                if junction.hasRemovedSourceGap {
                    Button {
                        restorePrimaryGap(junction)
                    } label: {
                        EditorSymbolLabel(String(format: appLocalized("还原前侧剪切缺口（已剪 %@）"), timelineTimestamp(junction.removedDuration)), systemImage: "arrow.uturn.backward")
                    }
                } else {
                    Button {
                        mergePrimarySegments(at: junction)
                    } label: {
                        EditorSymbolLabel("合并与前一片段", systemImage: "link")
                    }
                }
            }

            if let junction = nextJunction {
                if junction.hasRemovedSourceGap {
                    Button {
                        restorePrimaryGap(junction)
                    } label: {
                        EditorSymbolLabel(String(format: appLocalized("还原后侧剪切缺口（已剪 %@）"), timelineTimestamp(junction.removedDuration)), systemImage: "arrow.uturn.backward")
                    }
                } else {
                    Button {
                        mergePrimarySegments(at: junction)
                    } label: {
                        EditorSymbolLabel("合并与后一片段", systemImage: "link")
                    }
                }
            }

            if isLastSegment, let gap = primaryTrailingGap {
                Button {
                    restorePrimaryTrailingGap(gap)
                } label: {
                    EditorSymbolLabel(String(format: appLocalized("还原结尾剪辑（已剪 %@）"), timelineTimestamp(gap.removedDuration)), systemImage: "arrow.uturn.backward")
                }
            }
        }

        Divider()

        Button(role: .destructive) {
            selectPrimarySegment(segment.id)
            removeTimelineTarget(.primarySegment(segment.id))
        } label: {
            EditorSymbolLabel("删除主片段", systemImage: "trash")
        }
    }

    func timelinePlaybackRateMenu(currentRate: Double, isOverlay: Bool, setRate: @escaping (Double) -> Void) -> some View {
        let fastRates = [1.0, 1.5, 2.0, 4.0, 8.0, 12.0, 20.0, 50.0, 100.0]
        var rates = isOverlay ? [0.25, 0.5, 0.8] + fastRates : fastRates
        if !rates.contains(where: { abs($0 - currentRate) < 0.000_1 }) {
            rates.append(currentRate)
            rates.sort()
        }
        return Menu {
            ForEach(rates, id: \.self) { rate in
                Button {
                    setRate(rate)
                } label: {
                    if abs(currentRate - rate) < 0.000_1 {
                        EditorSymbolLabel(timelinePlaybackRateText(rate), systemImage: "checkmark")
                    } else {
                        Text(timelinePlaybackRateText(rate))
                    }
                }
            }
            if !isOverlay {
                Divider()
                Button {} label: {
                    EditorSymbolLabel("按住 Control 拖右端自由变速", systemImage: "arrow.left.and.right")
                }
                .disabled(true)
            }
        } label: {
            EditorSymbolLabel("片段速度", systemImage: "speedometer")
        }
    }

    func setPrimarySegmentPlaybackRate(_ id: UUID, rate: Double) {
        do {
            try editorStore.setPrimarySegmentPlaybackRate(
                id: id,
                rate: rate,
                sourceDurations: sourceDurations,
                actionName: "调整片段速度"
            )
            selectPrimarySegment(id)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func timelinePlaybackRateText(_ rate: Double) -> String {
        EditorSliderValueFormat.compact(rate, unit: "×")
    }

    func restorePrimaryGap(_ junction: EditorTimelineSegmentJunction) {
        let restoredID = UUID()
        do {
            try editorStore.restorePrimaryGap(
                previousSegmentID: junction.previousSegmentID,
                nextSegmentID: junction.nextSegmentID,
                restoredSegmentID: restoredID,
                sourceDurations: sourceDurations,
                actionName: "还原该处剪切"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            selectPrimarySegment(restoredID)
            seekToEditPoint(junction.outputTime)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func restorePrimaryLeadingGap() {
        let restoredID = UUID()
        do {
            try editorStore.restorePrimaryLeadingGap(
                restoredSegmentID: restoredID,
                sourceDurations: sourceDurations,
                actionName: "还原开头剪辑"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            selectPrimarySegment(restoredID)
            seekTimeline(to: 0)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func restorePrimaryTrailingGap(_ gap: EditorTimelineTrailingGap) {
        let restoredID = UUID()
        do {
            try editorStore.restorePrimaryTrailingGap(
                restoredSegmentID: restoredID,
                sourceDurations: sourceDurations,
                actionName: "还原结尾剪辑"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            selectPrimarySegment(restoredID)
            seekToEditPoint(gap.outputTime)
        } catch {
            onError(error.localizedDescription)
        }
    }

    func mergePrimarySegments(at junction: EditorTimelineSegmentJunction) {
        do {
            try editorStore.mergeAdjacentPrimarySegments(
                previousSegmentID: junction.previousSegmentID,
                nextSegmentID: junction.nextSegmentID,
                sourceDurations: sourceDurations,
                actionName: "合并相邻主片段"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            selectPrimarySegment(junction.previousSegmentID)
            seekToEditPoint(junction.outputTime)
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Keep one sampling window and one cache across stationary and moving
    /// states. Only the positions of its visible clip slices need to animate.
    func clipAudioWaveformOverlay(width: CGFloat, duration: TimeInterval, ripple: PrimaryRipple?) -> some View {
        let visible = clampedTimelineVisibleDocumentRange(width: width)
        let window = EditorTimelineWaveformPresentation.visibleWindow(
            documentWidth: width, outputDuration: duration,
            visibleRange: ripple?.samplingRange(visible, width: width) ?? visible
        )
        let flying = primaryReorderDraft?.segmentIDs ?? Set([draggedPrimarySegmentID].compactMap { $0 })
        let scale = width / max(duration, 0.001)
        // Reuse the original audio samples when neighbours slide. If their
        // source pixels would be outside the buffered window, request the
        // exact new sequence instead (also used for disjoint group moves).
        let reuse: PrimarySegmentReorderDraft? = {
            guard let draft = primaryReorderDraft, primaryPickedUp, !RecorderMotion.reduces,
                  draft.segmentIDs.count == 1 else { return nil }
            let delta = draft.original.outputDuration * scale
            if draft.destination < draft.originalIndex, window.documentOriginX > 0,
               visible.lowerBound - delta < window.documentOriginX { return nil }
            let right = window.documentOriginX + window.width
            if draft.destination > draft.originalIndex, right < width, visible.upperBound + delta > right { return nil }
            return draft
        }()
        let selected = editorStore.scenePresetPreviewSegmentIDs ?? selectedPrimarySegmentIDs
        var fixed: [TimelineWaveformSlot] = [], sliding: [TimelineWaveformSlot] = []
        for (index, segment) in primaryDisplaySegments.enumerated() {
            guard index != ripple?.index, !flying.contains(segment.id) else { continue }
            let x = segment.outputStart * scale - window.documentOriginX
            let start = max(x, 0)
            let end = min(x + max(segment.outputDuration * scale, 1), window.width)
            guard end > start else { continue }
            let slot = TimelineWaveformSlot(id: segment.id, x: start, width: max(1, end - start),
                                            sourceOffset: (reuse?.waveformSourceOffset(at: index) ?? 0) * scale,
                                            selected: selected.contains(segment.id))
            if ripple?.moves(index) == true { sliding.append(slot) } else { fixed.append(slot) }
        }
        func wave(_ slots: [TimelineWaveformSlot]) -> some View {
            clipWaveforms(width: window.width, outputStart: window.outputStart,
                          outputDuration: window.outputDuration, slots: slots, sourceSegments: reuse?.originalSegments)
                .offset(x: window.documentOriginX)
        }
        // Both masks read the same cached envelope. Only its transform changes
        // while dragging, never its audio plan or sample positions.
        return ZStack(alignment: .leading) {
            wave(fixed)
            if !sliding.isEmpty {
                wave(sliding).modifier(PrimaryNeighborTravel(owner: gestureOwnership, scale: scale, moves: true))
            }
        }
        .frame(width: width, height: waveformContentHeight, alignment: .leading)
        .accessibilityHidden(true)
    }

    /// Render one compact waveform for the entire moving block. Its sound
    /// follows the same grabbed point as the picture even across a reorder.
    @ViewBuilder
    func floatingPrimaryWaveform(width: CGFloat, duration: TimeInterval) -> some View {
        if let id = draggedPrimarySegmentID,
           let moving = primaryDisplaySegments.first(where: { $0.id == id }) {
            let draft = primaryReorderDraft
            let scale = width / max(duration, 0.001)
            let start = draft?.insertionTime ?? moving.outputStart
            let seconds = draft?.movingDuration ?? moving.outputDuration
            let origin = (start + (draft?.floatingOffset ?? 0)) * scale + primaryLiftOffset(for: id)
            let view = clampedTimelineVisibleDocumentRange(width: width)
            let buffer = draft == nil ? 0 : view.upperBound - view.lowerBound
            let left = max(origin, view.lowerBound - buffer)
            let right = min(origin + seconds * scale, view.upperBound + buffer)
            if right > left, scale > 0 {
                clipWaveforms(width: right - left,
                    outputStart: start + (left - origin) / scale, outputDuration: (right - left) / scale)
                    .mask {
                        RoundedRectangle(cornerRadius: 4)
                            .padding(.horizontal, min(5, (right - left) * 0.22))
                            .padding(.top, 3).padding(.bottom, 2)
                    }
                    .offset(x: left, y: primaryVisualTransferOffsetY - (RecorderMotion.reduces ? 0 : 2))
                    .modifier(TimelinePrimaryTravel(translation: $primarySegmentDragTranslation, follows: draft != nil))
            }
        }
    }

    func clipWaveforms(
        width: CGFloat,
        outputStart: TimeInterval,
        outputDuration: TimeInterval,
        slots: [TimelineWaveformSlot]? = nil,
        sourceSegments: [ResolvedRecordingSegment]? = nil
    ) -> EditorTimelineMergedWaveform {
        let segments = sourceSegments ?? primaryDisplaySegments
        let plan = waveformMediaPlan(for: segments)
        return EditorTimelineMergedWaveform(
            system: showsSystemWaveform ? systemWaveforms : [:],
            microphone: showsMicrophoneWaveform ? microphoneWaveforms : [:],
            systemPlan: plan?.systemAudio,
            microphonePlan: plan?.microphone,
            systemGains: waveformGainRanges(for: .system, segments: segments),
            microphoneGains: waveformGainRanges(for: .microphone, segments: segments),
            inserted: insertedClipWaveforms(plan: plan?.primary),
            width: width, height: waveformContentHeight,
            outputStart: outputStart, outputDuration: outputDuration,
            expanded: usesWaveformClips, slots: slots,
            reordering: primaryReorderDraft != nil && !RecorderMotion.reduces,
            timelineEnvelope: slots == nil ? nil : zoomControl.primaryWaveform)
    }

    private func waveformMediaPlan(for segments: [ResolvedRecordingSegment]) -> ProjectTimelineMediaPlan? {
        // A committed edit updates clip geometry immediately, while the media
        // session intentionally retains its previous plan until AVFoundation
        // is ready. Always map cached PCM through the displayed sequence,
        // including the first frame after the gesture draft is cleared.
        guard !mediaSession.recordings.ranges.isEmpty else { return nil }
        return derivedPresentationCache.waveformPlan(
            for: editorStore,
            generation: mediaSession.recordingRevision,
            segments: segments
        ) {
            var sources = mediaSession.recordings.ranges
            for id in sources.keys {
                sources[id]?.manifest = editorStore.project.source(id)?.media
            }
            return sources
        }
    }

    /// Inserted clips' own sound, drawn like the recording's: the same
    /// primary plan maps output time to file time (as preview/export do).
    func insertedClipWaveforms(plan: TimelineMediaPlan?) -> [WaveformEnvelopeChannel] {
        guard let plan, let inputs = timelineFiles?.insertedAudio else { return [] }
        return WaveformEnvelopeChannel.mainTrack(plan: plan, project: editorStore.previewProject,
                                                inputs: inputs, waveforms: insertedWaveforms)
    }

    func loadInsertedWaveforms() async {
        let inputs = timelineFiles?.insertedAudio ?? [:]
        let loaded = await EditorTimelineInsertedWaveformLoader.load(inputs: inputs, cached: insertedWaveforms)
        guard !Task.isCancelled, (timelineFiles?.insertedAudio ?? [:]) == inputs else { return }
        insertedWaveforms = loaded
    }

    func waveformGainRanges(
        for lane: EditorTimelineWaveformLane, segments: [ResolvedRecordingSegment]
    ) -> [EditorTimelineWaveformGainRange] {
        let project = editorStore.previewProject
        return segments.compactMap { segment in
            let overrides = project.timeline.primarySegmentAudioOverrides[segment.id]
                ?? PrimarySegmentAudioOverrides()
            let gain: Double
            switch lane {
            case .system:
                gain = (overrides.isSystemMuted ?? project.audio.isSystemMuted)
                    ? 0
                    : overrides.systemVolume ?? project.audio.systemVolume
            case .microphone:
                gain = (overrides.isMicrophoneMuted ?? project.audio.isMicrophoneMuted)
                    ? 0
                    : overrides.microphoneVolume ?? project.audio.microphoneVolume
            }
            return EditorTimelineWaveformGainRange(
                startTime: segment.outputStart,
                endTime: segment.outputEnd,
                gain: overrides.videoAudio == nil ? gain : 0
            )
        }
    }

    @MainActor
    var audioWaveformSourceKey: [UUID: EditorAudioWaveformSourceKey] {
        let recordings = mediaSession.recordings
        return recordings.inventories.reduce(into: [:]) { result, entry in
            let (id, inventory) = entry
            result[id] = EditorAudioWaveformSourceKey(source: recordings.screens[id],
                sourceRange: inventory.source.audioTimeRange,
                microphone: recordings.microphones[id],
                microphoneRange: inventory.microphone.audioTimeRange)
        }
    }

    func loadAudioWaveforms() async {
        let expected = audioWaveformSourceKey
        var systems: [UUID: EditorTimelineWaveformData] = [:]
        var microphones: [UUID: EditorTimelineWaveformData] = [:]
        for (id, key) in expected {
            let cachedSystem = systemWaveforms[id]
            let cachedMicrophone = microphoneWaveforms[id]
            async let system = EditorTimelineWaveformLoader.load(input: key.source,
                sourceRange: key.sourceRange, cached: cachedSystem)
            async let microphone = EditorTimelineWaveformLoader.load(input: key.microphone,
                sourceRange: key.microphoneRange, cached: cachedMicrophone)
            let loaded = await (system, microphone)
            guard !Task.isCancelled, audioWaveformSourceKey == expected else { return }
            systems[id] = loaded.0
            microphones[id] = loaded.1
        }
        systemWaveforms = systems
        microphoneWaveforms = microphones
    }

    /// Alt+悬停主片段轨时的裁剪落点：原始 hover x，或在 7pt 内磁吸到最近的
    /// 片段端点/播放头。
    func snappedCutX(width: CGFloat, duration: TimeInterval) -> CGFloat? {
        guard isOptionHeld,
              let point = hoveredTimelineCutPoint,
              point.y >= primaryLaneTop,
              point.y <= primaryLaneTop + primaryTimelineHeight else { return nil }
        let x = point.x + (timelineScrollView?.timelineVisibleMediaRect.origin.x ?? 0)
        return EditorPrimaryTimelinePresentation.snappedCutX(
            pointerX: x,
            width: width,
            duration: duration,
            segments: primaryDisplaySegments,
            playbackTime: playbackTime
        )
    }

    var displayedEffectTimeline: ProjectTimeline {
        if let primaryReorderPreviewTimeline { return primaryReorderPreviewTimeline }
        return liftedEffectID == nil ? editorStore.previewProject.timeline : editorStore.project.timeline
    }

    var primaryDisplaySegments: [ResolvedRecordingSegment] {
        if let primaryReorderDraft { return primaryReorderDraft.segments }
        // Ripple is a drawing transform only. Keep the original clock and
        // hit regions stable until one undoable edit commits on mouse-up.
        return timelineMap?.segments ?? []
    }

    func primaryFrame(_ segment: ResolvedRecordingSegment, scale: CGFloat) -> CGRect {
        CGRect(x: segment.outputStart * scale, y: primaryLaneTop + EditorTimelineClipGeometry.pictureInset,
               width: max(1, segment.outputDuration * scale), height: primaryVideoHeight)
    }

    private func primaryOutsideGrip(at point: CGPoint, laneWidth: CGFloat, duration: TimeInterval)
        -> (segment: ResolvedRecordingSegment, edge: RecordingSegmentTrimEdge)? {
        guard let selected = selectedPrimarySegmentID, selectedPrimarySegmentIDs.count <= 1,
              !timelinePressModifiers.contains(.option),
              let segment = primaryDisplaySegments.first(where: { $0.id == selected }) else { return nil }
        let scale = laneWidth / max(duration, 0.001)
        let rect = primaryFrame(segment, scale: scale)
        guard let leading = TimelineTrimGrip.leadingEdge(at: point, in: rect, primary: true) else { return nil }
        return (segment, leading ? .left : .right)
    }

    /// Both sides of the visible seam extend/shorten the preceding clip.
    /// Only an explicit grip inside the next face trims its head. Query the
    /// committed timeline, including while preview media is still rebuilding.
    private func trailingOwner(at x: CGFloat, width: CGFloat, map: TimelineMap) -> ResolvedRecordingSegment? {
        guard width > 0, map.outputDuration > 0, map.segments.count > 1 else { return nil }
        let scale = width / map.outputDuration
        let radius = EditorTimelineClipGeometry.halfGap + 1
        var lo = 0, hi = map.segments.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if map.segments[mid].outputEnd * scale < x - radius { lo = mid + 1 } else { hi = mid }
        }
        // Constrain the hit band for tiny slices. Never steal the body or
        // the opposite handle, even if several cuts share a screen pixel.
        while lo + 1 < map.segments.count {
            let left = map.segments[lo], right = map.segments[lo + 1]
            let dx = left.outputEnd * scale - x
            if dx > radius { break }
            let limit = min(radius, min(left.outputDuration, right.outputDuration) * scale / 3)
            if abs(dx) <= limit { return left }
            lo += 1
        }
        return nil
    }

    func primaryTrimEdge(at localX: CGFloat, segmentWidth: CGFloat) -> RecordingSegmentTrimEdge? {
        // Leave a usable body on short clips; only actual endpoints resize.
        let edgeWidth = min(12, segmentWidth / 3)
        if localX <= edgeWidth { return .left }
        if localX >= segmentWidth - edgeWidth { return .right }
        return nil
    }

    // A clip's controls can outlive many zoom ticks. Use the displayed width
    // at mouse-down, then keep that scale fixed for this particular press.
    var primaryInteractionWidth: CGFloat {
        max((timelineScrollView?.documentView as? NativeTimelineDocument)?.mediaWidth ?? timelineContentWidth, 1)
    }

    /// The monitor has saved the real modifiers for the pointer session.
    /// Deliver an ordinary primary press on the speed handle so AppKit won't
    /// consume Control-click for its contextual menu before a drag can start.
    func primaryRetimeMouseDown(_ event: NSEvent) -> NSEvent {
        guard event.modifierFlags.contains(.control), !event.modifierFlags.contains(.option),
              !editorStore.cropPresentation.isActive, !editorStore.monitorMode.focused,
              !editorStore.trackLocks.tracks.contains(.primary),
              let document = timelineScrollView?.documentView as? NativeTimelineDocument else { return event }
        var point = document.convert(event.locationInWindow, from: nil)
        point.x -= document.mediaInset
        let top = primaryLaneTop + EditorTimelineClipGeometry.pictureInset
        let width = document.mediaWidth
        guard (top..<(top + primaryVideoHeight)).contains(point.y), width > 0,
              (0...width).contains(point.x), let map = timelineMap, map.outputDuration > 0 else { return event }
        let duration = map.outputDuration
        if trailingOwner(at: point.x, width: width, map: map) == nil {
            if let grip = primaryOutsideGrip(at: point, laneWidth: width, duration: duration) {
                guard grip.edge == .right else { return event }
            } else {
                guard let segment = map.segment(atOutputTime: point.x / width * duration) else { return event }
                let frame = primaryFrame(segment, scale: width / duration)
                guard primaryTrimEdge(at: point.x - frame.minX, segmentWidth: frame.width) == .right else { return event }
            }
        }
        return NSEvent.mouseEvent(with: .leftMouseDown, location: event.locationInWindow,
            modifierFlags: event.modifierFlags.subtracting(.control), timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber,
            clickCount: event.clickCount, pressure: event.pressure) ?? event
    }

    func primarySegmentPointerGesture(segment cell: ResolvedRecordingSegment?) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
            .onChanged { value in
                if primaryPointerSession == nil {
                    guard gestureOwnership.activeIntent == nil else { return }
                    let laneWidth = primaryInteractionWidth
                    guard let map = timelineMap, map.outputDuration > 0 else { return }
                    let duration = map.outputDuration
                    let x = value.startLocation.x
                    guard let segment = map.segment(atOutputTime: x / laneWidth * duration)
                        ?? (x >= laneWidth && x - laneWidth < 1 ? map.segments.last : nil) else { return }
                    let seam = timelinePressModifiers.contains(.option) ? nil
                        : trailingOwner(at: x, width: laneWidth, map: map)
                    let originX = CGFloat(segment.outputStart / max(duration, 0.001)) * laneWidth
                    let segmentWidth = CGFloat(segment.outputDuration / max(duration, 0.001)) * laneWidth
                    let grip = primaryOutsideGrip(at: value.startLocation, laneWidth: laneWidth, duration: duration)
                    let edge = grip?.edge ?? primaryTrimEdge(at: value.startLocation.x - originX, segmentWidth: segmentWidth)
                    let junction = grip == nil && !editorStore.trackLocks.tracks.contains(.primary) ? primarySegmentJunctions.first {
                        let bordersPressedEdge = (edge == .left && $0.nextSegmentID == segment.id)
                            || (edge == .right && $0.previousSegmentID == segment.id)
                        return bordersPressedEdge
                            && abs(CGFloat($0.outputTime / max(duration, 0.001)) * laneWidth - value.startLocation.x) <= 4
                    } : nil
                    primaryPointerSession = PrimarySegmentPointerSession(
                        cellID: cell?.id, pressedID: segment.id,
                        segment: seam ?? grip?.segment ?? segment,
                        edge: seam == nil ? edge : .right,
                        modifiers: timelinePressModifiers, junction: junction,
                        laneWidth: laneWidth, duration: duration, startX: value.startLocation.x
                    )
                }
                guard var press = primaryPointerSession, press.cellID == cell?.id,
                      !press.modifiers.contains(.option) else { return }
                if !press.isDragging {
                    guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
                    press.isDragging = true
                    primaryPointerSession = press
                    hoveredCut = nil
                }
                if updatePrimaryVisualTransfer(press, location: value.location, translation: value.translation) { return }
                updatePrimaryPointerDrag(press, translation: value.translation.width)
            }
            .onEnded { value in
                EditorDragFrameCoalescer.shared.flush()
                guard let press = primaryPointerSession, press.cellID == cell?.id else { return }
                defer { primaryPointerSession = nil; NSCursor.arrow.set() }
                if press.isDragging {
                    let segment = press.segment
                    if updatePrimaryVisualTransfer(press, location: value.location, translation: value.translation),
                       let target = primaryVisualTransferTarget {
                        let time = primaryVisualTransferTime
                        interactionMotion.surface?.cancel()
                        endPrimarySegmentDrag()
                        primaryVisualDropLane = nil
                        endTimelineGesture(.primaryMove(segment.id))
                        placePrimaryVisualOnOverlay(segment.id, at: time, target: target, copy: false)
                        return
                    }
                    updatePrimaryPointerDrag(press, translation: value.translation.width)
                    if let edge = press.edge {
                        let intent = gestureOwnership.activeIntent
                        guard intent == .primaryTrim(segment.id, edge) || intent == .primaryRetime(segment.id) else { return }
                        EditorDragFrameCoalescer.shared.flush()
                        playbackController.endScrubbing()
                        settlePrimaryTrim(press, edge: edge)
                        if intent == .primaryRetime(segment.id) { commitPrimaryRetimeDraft() }
                        else { commitPrimaryTrimDraft() }
                        if let intent { endTimelineGesture(intent) }
                    } else {
                        finishPrimarySegmentDrag(segmentID: segment.id)
                        endTimelineGesture(.primaryMove(segment.id))
                    }
                } else if press.modifiers.contains(.option) {
                    let localX = value.startLocation.x - CGFloat(press.segment.outputStart / max(press.duration, 0.001)) * press.laneWidth
                    splitPrimarySegmentAtClick(segment: press.segment, location: CGPoint(x: localX, y: 0),
                        segmentWidth: CGFloat(press.segment.outputDuration / max(press.duration, 0.001)) * press.laneWidth)
                } else if !press.modifiers.contains(.shift), !press.modifiers.contains(.command),
                          let junction = press.junction {
                    hoveredCut = nil
                    if junction.hasRemovedSourceGap { restorePrimaryGap(junction) }
                    else { mergePrimarySegments(at: junction) }
                } else {
                    selectPrimarySegment(press.pressedID, extendingWith: press.modifiers)
                }
            }
    }

    private func updatePrimaryPointerDrag(_ press: PrimarySegmentPointerSession,
                                         translation: CGFloat) {
        if let edge = press.edge {
            updatePrimaryTrim(segment: press.segment, edge: edge, translation: translation,
                              laneWidth: press.laneWidth, duration: press.duration,
                              isRetime: edge == .right && press.modifiers.contains(.control))
        } else {
            guard beginTimelineGesture(.primaryMove(press.segment.id)) else { return }
            if draggedPrimarySegmentID == nil && interactionMotion.pickup == nil {
                // The grabbed card is already highlighted. Only a range or
                // additive selection changes which clips travel together.
                // Avoid switching the inspector under the pointer mid-move.
                if !selectedPrimarySegmentIDs.contains(press.segment.id),
                   !press.modifiers.intersection([.command, .shift]).isEmpty {
                    selectPrimarySegment(press.segment.id, extendingWith: press.modifiers)
                }
                playbackController.pause(revealingPlayhead: false)
            }
            updatePrimarySegmentDrag(segmentID: press.segment.id, translation: translation,
                laneWidth: press.laneWidth, duration: press.duration)
        }
    }

    private func updatePrimaryTrim(segment: ResolvedRecordingSegment, edge: RecordingSegmentTrimEdge,
                                   translation: CGFloat, laneWidth: CGFloat, duration: TimeInterval,
                                   isRetime: Bool) {
        let intent: EditorTimelineGestureIntent = isRetime ? .primaryRetime(segment.id) : .primaryTrim(segment.id, edge)
        guard beginTimelineGesture(intent) else { return }
        if primaryTrimDraft == nil && primaryRetimeDraft == nil { selectPrimarySegment(segment.id) }
        if isRetime {
            let original = primaryRetimeDraft?.original ?? segment
            let rawEndTime = original.outputEnd + TimeInterval(
                translation / max(laneWidth, 1)
            ) * duration
            let minimumDuration = original.sourceDuration
                / RecordingSegment.maximumPlaybackRate
            let proposedDuration = min(
                max(magneticTime(rawEndTime, width: laneWidth, duration: duration) - segment.outputStart, minimumDuration),
                segment.sourceDuration
            )
            timelineSnap.validate(edges: [segment.outputStart + proposedDuration])
            let proposedRate = min(max(
                segment.sourceDuration / max(proposedDuration, 0.000_1),
                1
            ), RecordingSegment.maximumPlaybackRate)
            let retimeDraft = PrimarySegmentRetimeDraft(
                segmentID: segment.id,
                original: original,
                proposedRate: proposedRate
            )
            guard primaryRetimeDraft != retimeDraft else { return }
            primaryRetimeDraft = retimeDraft
            previewPrimaryEdge(segment, edge: .right, time: segment.outputStart + proposedDuration,
                               scale: laneWidth / duration, seek: segment.outputStart + proposedDuration)
            return
        }
        let origin: PrimarySegmentTrimDraft
        if let current = primaryTrimDraft,
           current.segmentID == segment.id,
           current.edge == edge {
            origin = current
        } else {
            guard let map = timelineMap,
                  let created = EditorPrimaryTimelinePresentation.trimDraftOrigin(
                      segmentID: segment.id,
                      edge: edge,
                      map: map,
                      sourceDurations: sourceDurations,
                      minimumSegmentDuration: minimumPrimarySegmentDuration
                  ) else { return }
            origin = created
        }
        let rawOutputTime = EditorPrimaryTimelinePresentation.trimOutputTime(
            for: origin.original,
            edge: edge,
            translation: translation,
            laneWidth: laneWidth,
            outputDuration: duration,
            minimumSegmentDuration: minimumPrimarySegmentDuration,
            minimumOutputTime: origin.minimumOutputTime,
            maximumOutputTime: origin.maximumOutputTime
        )
        let frameTime = snappedEditableTime(
            rawOutputTime,
            lowerBound: origin.minimumOutputTime,
            upperBound: origin.maximumOutputTime
        )
        let outputTime = min(max(magneticTime(frameTime, width: laneWidth, duration: duration,
            initial: [edge == .left ? origin.original.outputStart : origin.original.outputEnd],
            legalTargets: origin.minimumOutputTime...origin.maximumOutputTime),
            origin.minimumOutputTime), origin.maximumOutputTime)
        timelineSnap.validate(edges: [outputTime])
        let draft = PrimarySegmentTrimDraft(
            segmentID: segment.id,
            edge: edge,
            original: origin.original,
            minimumOutputTime: origin.minimumOutputTime,
            maximumOutputTime: origin.maximumOutputTime,
            proposedOutputTime: outputTime
        )
        guard primaryTrimDraft != draft else { return }
        primaryTrimDraft = draft
        previewPrimaryEdge(segment, edge: edge, time: outputTime, scale: laneWidth / duration,
                           seek: EditorPrimaryTimelinePresentation.trimPreviewTime(
                               for: draft, frameDuration: timelineFrameDuration))
    }

    private func previewPrimaryEdge(_ segment: ResolvedRecordingSegment, edge: RecordingSegmentTrimEdge,
                                    time: TimeInterval, scale: CGFloat, seek: TimeInterval) {
        let length = edge == .left ? segment.outputEnd - time : time - segment.outputStart
        gestureOwnership.primaryPreview = PrimaryEdgePreview(
            segment, edge: edge, time: time, retime: primaryRetimeDraft?.proposedRate
        )
        interactionMotion.surface?.primaryEdge(id: segment.id, frame: primaryFrame(segment, scale: scale),
            leading: edge == .left, edge: time * scale,
            length: length, delta: length - segment.outputDuration)
        let pressID = primaryPointerSession?.id
        EditorDragFrameCoalescer.shared.submit {
            guard let pressID, primaryPointerSession?.id == pressID else { return }
            playbackController.beginScrubbing()
            playbackController.updateScrubbing(to: seek)
        }
    }

    var minimumPrimarySegmentDuration: TimeInterval {
        timelineFrameDuration
    }

    var primarySplitTime: TimeInterval {
        effectiveTimelineEditTime
    }

    var primarySplitCandidate: ResolvedRecordingSegment? {
        let splitTime = primarySplitTime
        guard let segment = timelineMap?.segment(atOutputTime: splitTime),
              splitTime - segment.outputStart >= minimumPrimarySegmentDuration,
              segment.outputEnd - splitTime >= minimumPrimarySegmentDuration
        else { return nil }
        return segment
    }

    func canSplitPrimarySegment(_ segment: ResolvedRecordingSegment) -> Bool {
        primarySplitCandidate?.id == segment.id
    }

    private func primaryRippleCandidate(_ edge: RecordingSegmentTrimEdge) -> ResolvedRecordingSegment? {
        let time = effectiveTimelineEditTime
        guard let segment = timelineMap?.segment(atOutputTime: time) else { return nil }
        let before = time - segment.outputStart, after = segment.outputEnd - time
        let removed = edge == .left ? before : after
        let kept = edge == .left ? after : before
        guard removed > timelineFrameDuration / 2, kept >= minimumPrimarySegmentDuration else { return nil }
        return segment
    }

    /// A context menu owns its segment even if a different lane has the
    /// keyboard focus. Revalidate the playhead when the menu action runs.
    func rippleTrimPrimarySegment(_ edge: RecordingSegmentTrimEdge, id: UUID? = nil) {
        guard let segment = primaryRippleCandidate(edge), id == nil || segment.id == id else { return }
        let time = effectiveTimelineEditTime
        do {
            try editorStore.trimPrimarySegment(
                id: segment.id, edge: edge, toOutputTime: time, sourceDurations: sourceDurations,
                actionName: edge == .left ? "波纹删除播放头之前" : "波纹删除播放头之后"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            selectPrimarySegment(segment.id)
            if edge == .left { seekToEditPoint(segment.outputStart) }
            else { seekTimeline(to: time) }
        } catch {
            onError(error.localizedDescription)
        }
    }

    func selectPrimarySegment(_ id: UUID) {
        if !multiSelection.isEmpty { multiSelection = [] }
        if selectedPrimarySegmentIDs != [id] { selectedPrimarySegmentIDs = [id] }
        editorStore.selection = .primarySegment(id)
        // A direct pick has an unambiguous scene. Resolve it before the
        // inspector is laid out, avoiding a second pass for the prior scene.
        if editorStore.interaction == nil, editorStore.sceneEditingSegmentID != id,
           editorStore.project.timeline.recordingSegment(id: id) != nil {
            editorStore.sceneEditingSegmentID = id
        }
    }

    func selectPrimarySegment(
        _ id: UUID,
        extendingWith modifiers: NSEvent.ModifierFlags
    ) {
        let additive = !modifiers.intersection([.shift, .command]).isEmpty
        if additive { multiSelection = itemsForExtendingSelection }
        let anchor: UUID? = if case let .primarySegment(start) = rangeAnchor, selectedPrimarySegmentIDs.contains(start) {
            start
        } else { selectedPrimarySegmentID }
        if modifiers.contains(.shift), let anchor, let segments = timelineMap?.segments,
           let span = EditorRangeSelection.span(from: anchor, through: id, in: segments.map(\.id)) {
            rangeAnchor = .primarySegment(anchor)
            if modifiers.contains(.command) { selectedPrimarySegmentIDs.formUnion(span) }
            else { multiSelection = []; selectedPrimarySegmentIDs = span }
            editorStore.selection = .primarySegment(id)
            return
        }
        rangeAnchor = .primarySegment(id)
        if additive {
            if modifiers.contains(.command), selectedPrimarySegmentIDs.contains(id) {
                selectedPrimarySegmentIDs.remove(id)
                if selectedPrimarySegmentIDs.isEmpty {
                    editorStore.selection = multiSelection.first ?? .canvas
                } else if selectedPrimarySegmentID == id {
                    let nextID = timelineMap?.segments.first(where: {
                        selectedPrimarySegmentIDs.contains($0.id)
                    })?.id
                    editorStore.selection = nextID.map(EditorSelection.primarySegment)
                        ?? .canvas
                }
            } else {
                selectedPrimarySegmentIDs.insert(id)
                editorStore.selection = .primarySegment(id)
            }
            return
        }
        selectPrimarySegment(id)
    }

    func prepareEmptyTimelineClick() {
        // The first click on a creation lane only deselects. A deliberate
        // drag can still draw a range, or a second click can insert a clip.
        emptyClickClearsSelection = editorStore.hasSelectedClips || editorStore.timelineMarkerSelection != nil
            || pressHadMediaSelection
            || !editorStore.mediaSelection.ids.isEmpty
        clearTimelineSelection()
    }

    func clearTimelineSelection() {
        primaryTrimDraft = nil
        primaryRetimeDraft = nil
        hoveredPrimarySegmentID = nil
        hoveredZoomID = nil
        hoveredMotionClip = nil
        hoveredOverlaySelection = nil
        if selectedCameraSyncAnchorID != nil { dismissCameraSyncSelection() }
        rangeAnchor = nil
        editorStore.clearWorkspaceSelection()
        playbackController.endHoverPreview()
    }

    func splitPrimarySegmentAtPlayhead() {
        guard primarySplitCandidate != nil else { return }
        performPrimarySplit(at: primarySplitTime)
    }

    /// The Cut tool's entry: the caller has already validated the time.
    func splitPrimarySegment(atCutTime time: TimeInterval) {
        performPrimarySplit(at: time)
    }

    /// A cut changes ownership, not the position of the retained pictures.
    /// Commit both pieces and the right-hand selection atomically, preventing
    /// lane membership/selection animations from shrinking and sliding them.
    /// Both retained pieces remain visible at their original hit areas.
    private func performPrimarySplit(at splitTime: TimeInterval) {
        let rightID = UUID()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        do {
            try withTransaction(transaction) {
                try editorStore.splitPrimarySegment(
                    atOutputTime: splitTime,
                    sourceDurations: sourceDurations,
                    newRightSegmentID: rightID,
                    actionName: "分割主片段"
                )
                hoveredPrimarySegmentID = nil
                selectPrimarySegment(rightID)
                seekTimeline(to: min(splitTime, timelineDuration))
            }
            primarySeamCue = TimelineSeamCue(time: splitTime, kind: .split)
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Option+单击快捷切分：按点击位置的比例换算输出时间，与剪刀按钮同一条
    /// 领域路径（不可分割的位置——太靠近端点——直接忽略，不打扰正常点选）。
    func splitPrimarySegmentAtClick(
        segment: ResolvedRecordingSegment,
        location: CGPoint,
        segmentWidth: CGFloat
    ) {
        guard NSEvent.modifierFlags.contains(.option) else { return }
        let fraction = TimeInterval(min(max(location.x / max(segmentWidth, 1), 0), 1))
        var outputTime = EditorPrimarySegmentGeometry.outputTime(
            in: segment,
            atFraction: fraction
        )
        // 磁吸：落点在片段端点或播放头附近（与剪刀提示同一 7pt 容差）时对齐。
        let laneWidth = max(timelineContentWidth, 1)
        let outputX = CGFloat(outputTime / max(timelineDuration, 0.001)) * laneWidth
        let snappedX = EditorPrimaryTimelinePresentation.snappedCutX(
            pointerX: outputX,
            width: laneWidth,
            duration: timelineDuration,
            segments: primaryDisplaySegments,
            playbackTime: playbackTime
        )
        outputTime = EditorTimelineMath.clampedTime(
            atX: Double(snappedX),
            width: Double(laneWidth),
            duration: timelineDuration
        )
        outputTime = snappedEditableTime(
            outputTime,
            lowerBound: segment.outputStart,
            upperBound: segment.outputEnd
        )
        guard outputTime > segment.outputStart + minimumPrimarySegmentDuration,
              outputTime < segment.outputEnd - minimumPrimarySegmentDuration else { return }
        performPrimarySplit(at: outputTime)
    }

    func movePrimarySegment(_ draggedID: UUID, toIndex destination: Int) {
        guard let map = timelineMap,
              let oldIndex = map.segments.firstIndex(where: { $0.id == draggedID }),
              map.segments.indices.contains(destination), destination != oldIndex else { return }
        do {
            try editorStore.movePrimarySegment(
                id: draggedID,
                toIndex: destination,
                sourceDurations: sourceDurations,
                actionName: "调整主片段顺序"
            )
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
            hoveredPrimarySegmentID = nil
            selectPrimarySegment(draggedID)
            if let updatedMap = try? EditorPrimaryTimelinePresentation.timelineMap(
                sourceDurations: sourceDurations,
                project: editorStore.project
            ), let moved = updatedMap.segments.first(where: { $0.id == draggedID }) {
                seekToEditPoint(moved.outputStart)
            }
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// EDT-016: reordering stays inside the timeline's own gesture lifecycle.
    /// SwiftUI/AppKit drag-and-drop can outlive its source view when the window
    /// deactivates, leaving the source segment permanently dimmed. A direct
    /// drag has a deterministic end/cancel path and never creates an external
    /// pasteboard session.
    func updatePrimarySegmentDrag(
        segmentID: UUID,
        translation: CGFloat,
        laneWidth: CGFloat,
        duration: TimeInterval
    ) {
        if draggedPrimarySegmentID == nil && interactionMotion.pickup == nil {
            guard let map = timelineMap,
                  let draft = PrimarySegmentReorderDraft(
                    segmentID: segmentID,
                    selectedIDs: selectedPrimarySegmentIDs,
                    segments: map.segments,
                    overlayRanges: overlayTimelineClips.map { ($0.id, $0.timing.startTime, $0.timing.endTime) }
                  )
            else { return }
            timelineSnap.reset()
            interactionMotion.pickup = draft
        }
        guard var draft = interactionMotion.pickup, draft.segmentID == segmentID else { return }
        let segment = draft.original
        let rawDelta = Double(translation / max(laneWidth, 1)) * duration
        let delta = magneticDelta(rawDelta, start: segment.outputStart,
            end: segment.outputEnd, mode: .move, width: laneWidth, duration: duration)
        let changed = draft.update(translation: delta)
        let scale = laneWidth / max(duration, 0.001)
        let pickedUp = draft.segmentIDs.count == 1 && interactionMotion.surface?.move(
            id: segmentID, frame: primaryFrame(segment, scale: scale), hue: .primary,
            offset: CGSize(width: translation, height: 0),
            target: CGPoint(x: draft.insertionTime * scale, y: primaryLaneTop + EditorTimelineClipGeometry.pictureInset),
            caption: "#\(draft.destination + 1)   \(timelineTimestamp(draft.insertionTime))",
            cursor: (primaryPointerSession?.startX ?? 0) + translation,
            shadeOrigin: primaryReorderDraft == nil && interactionMotion.reordering == nil) == true
        // Keep the pointer responsive while the new slot is being resolved.
        // Publish the lane order and its dependent tracks in one layout pass.
        if changed { interactionMotion.pickup = draft }
        if !pickedUp {
            primarySegmentDragTranslation = delta * scale
            if draggedPrimarySegmentID == nil { draggedPrimarySegmentID = segmentID }
            if changed || primaryReorderDraft == nil { primaryReorderDraft = draft }
        }
        guard changed else { return }
        let revision = editorStore.timelineRevision
        interactionMotion.previewReorder(draft, timeline: editorStore.project.timeline, durations: sourceDurations) { result in
            guard editorStore.timelineRevision == revision,
                  gestureOwnership.activeIntent == .primaryMove(segmentID),
                  interactionMotion.pickup?.destination == draft.destination else { return }
            if pickedUp, primaryReorderDraft == nil, !showsCameraSyncTimeline,
               !motionGroupFolded {
                if interactionMotion.reordering == nil {
                    interactionMotion.reordering = TimelineReorderProjection(
                        scroll: timelineScrollView, id: segmentID, scene: scaleScene(width: laneWidth))
                }
                if let projection = interactionMotion.reordering {
                    projection.apply(draft, timeline: result, store: editorStore, durations: sourceDurations)
                    interactionMotion.surface?.revealSlot()
                    return
                }
            }
            if pickedUp {
                draggedPrimarySegmentID = segmentID
                primaryPickedUp = true
                primaryReorderDraft = draft
                interactionMotion.surface?.revealSlot()
            }
            primaryReorderPreviewTimeline = result
        }
    }

    // A cross-track transfer also moves vertically. Horizontal travel uses
    // a local binding below the viewport, shared by the picture and sound.
    func primaryLiftOffset(for id: UUID) -> CGFloat {
        !primaryPickedUp && primaryVisualTransferTarget != nil && draggedPrimarySegmentID == id
            ? primarySegmentDragTranslation : 0
    }

    private func finishPrimarySegmentDrag(segmentID: UUID) {
        interactionMotion.surface?.land(beforeReorder: interactionMotion.reordering != nil)
        defer { endPrimarySegmentDrag() }
        guard let draft = interactionMotion.pickup, draft.segmentID == segmentID,
              timelineMap?.segments == draft.originalSegments else { return }
        if !selectedPrimarySegmentIDs.contains(segmentID) {
            rangeAnchor = .primarySegment(segmentID)
            selectPrimarySegment(segmentID)
        } else if editorStore.selection != .primarySegment(segmentID) {
            editorStore.selection = .primarySegment(segmentID)
        }
        // The latest pointer result is authoritative even if the projection
        // worker has not returned. Never re-hit-test moving neighbours.
        guard draft.segments.map(\.id) != draft.originalSegments.map(\.id) else { return }
        do {
            let timeline = try interactionMotion.resolveReorder(draft, timeline: editorStore.project.timeline,
                                                               durations: sourceDurations)
            try editorStore.replaceTimeline(with: timeline, actionName: "调整主片段顺序")
            if selectedPrimarySegmentIDs != draft.segmentIDs { selectedPrimarySegmentIDs = draft.segmentIDs }
            if editorStore.selection != .primarySegment(segmentID) { editorStore.selection = .primarySegment(segmentID) }
            if let moved = draft.segments.first(where: { $0.id == segmentID }) { seekToEditPoint(moved.outputStart) }
        } catch { onError(error.localizedDescription) }
    }

    func removePrimarySegment(id: UUID) {
        let segmentIDs = EditorTimelineSelectionPresentation.primarySegmentIDs(
            in: editorStore.project.timeline.sourceSequence
        )
        guard let removedIndex = segmentIDs.firstIndex(of: id) else { return }
        do {
            try editorStore.removePrimarySegment(
                id: id,
                sourceDurations: sourceDurations,
                actionName: "删除主片段"
            )
        } catch {
            // The final primary segment remains the only intentional removal
            // restriction. Timed effects are reauthored by the ripple model.
            onError(error.localizedDescription)
            return
        }

        primaryTrimDraft = nil
        primaryRetimeDraft = nil
        hoveredPrimarySegmentID = nil
        let updatedIDs = EditorTimelineSelectionPresentation.primarySegmentIDs(
            in: editorStore.project.timeline.sourceSequence
        )
        if !updatedIDs.isEmpty {
            let nextIndex = min(removedIndex, updatedIDs.count - 1)
            selectPrimarySegment(updatedIDs[nextIndex])
            let updatedMap = try? EditorPrimaryTimelinePresentation.timelineMap(
                sourceDurations: sourceDurations,
                project: editorStore.project
            )
            if let segments = updatedMap?.segments, segments.indices.contains(nextIndex) {
                let seam = removedIndex < segments.count ? segments[nextIndex].outputStart : segments[nextIndex].outputEnd
                primarySeamCue = TimelineSeamCue(time: seam, kind: .ripple)
            }
            seekTimeline(to: min(playbackTime, updatedMap?.outputDuration ?? playbackTime))
        } else {
            editorStore.selection = .screen
        }
    }

    private func settlePrimaryTrim(_ press: PrimarySegmentPointerSession, edge: RecordingSegmentTrimEdge) {
        guard let surface = interactionMotion.surface else { return }
        let scale = press.laneWidth / max(press.duration, 0.001)
        // Right trims and retimes have already arrived. Only a leading
        // trim needs to restore the row's temporary origin to document zero.
        guard edge == .left, let trim = primaryTrimDraft else {
            surface.cancel()
            return
        }
        surface.recenterPrimary(by: (trim.original.outputStart - trim.proposedOutputTime) * scale,
                                frame: primaryFrame(press.segment, scale: scale))
    }

    func commitPrimaryTrimDraft() {
        guard let draft = primaryTrimDraft else { return }
        defer {
            primaryTrimDraft = nil
            primaryRetimeDraft = nil
        }
        let finalPlayheadTime: TimeInterval = switch draft.edge {
        case .left: draft.original.outputStart
        case .right: draft.proposedOutputTime
        }
        do {
            try editorStore.trimPrimarySegment(
                id: draft.segmentID,
                edge: draft.edge,
                toOutputTime: draft.proposedOutputTime,
                sourceDurations: sourceDurations,
                actionName: "裁切主片段"
            )
        } catch {
            // Timed effects follow the same ripple edit. Only genuinely invalid
            // segment bounds should now reach this error path.
            onError(error.localizedDescription)
            return
        }
        selectPrimarySegment(draft.segmentID)
        // The drag sampled the old composition clock. Re-anchor once at the
        // resulting edit point so the replacement generation preserves the
        // intended frame instead of an unrelated pre-ripple position.
        seekTimeline(to: finalPlayheadTime)
    }

    func commitPrimaryRetimeDraft() {
        guard let draft = primaryRetimeDraft else { return }
        defer { primaryRetimeDraft = nil }
        setPrimarySegmentPlaybackRate(
            draft.segmentID,
            rate: draft.proposedRate
        )
        seekTimeline(
            to: draft.original.outputStart
                + draft.original.sourceDuration / draft.proposedRate
        )
    }
}
