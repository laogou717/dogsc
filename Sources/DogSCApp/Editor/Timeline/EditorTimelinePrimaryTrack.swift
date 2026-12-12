import AppKit
import RecorderCore
import SwiftUI

extension EditorTimelineView {
    func primarySegmentLabel(
        segment: ResolvedRecordingSegment,
        height: CGFloat,
        width: CGFloat,
        emphasis: EditorTimelineClipEmphasis,
        filmstripVisibleRange: ClosedRange<CGFloat>,
        filmstripPriorityRange: ClosedRange<CGFloat>
    ) -> some View {
        let contentHeight = max(height - EditorTimelineClipGeometry.contentInset * 2, 1)
        let bandHeight = showsClipWaveforms
            ? contentHeight * EditorTimelineClipGeometry.waveformBandFraction : 0
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(EditorConsole.Track.primary.primaryTimelineSurface(emphasis))
            VStack(spacing: 0) {
                // Keep the filmstrip's identity and decoded frames across
                // mode changes. The audio band never covers the picture.
                Group {
                    if let media = segment.media {
                        // An inserted video shows its own frames, tinted as video.
                        InsertedMediaFilmstrip(media: media, sourceStart: segment.sourceStart,
                                               sourceDuration: segment.sourceDuration,
                                               visibleRange: filmstripVisibleRange,
                                               priorityRange: filmstripPriorityRange,
                                               isEnabled: !usesWaveformClips && !playbackController.isPlaying
                                                   && editorStore.interaction == nil
                                                   && gestureOwnership.activeIntent == nil)
                    } else {
                        EditorTimelineFilmstrip(mediaSession: mediaSession, sourceID: segment.sourceID,
                            sourceStart: segment.sourceStart, sourceDuration: segment.sourceDuration,
                            visibleRange: filmstripVisibleRange,
                            priorityRange: filmstripPriorityRange,
                            isEnabled: !usesWaveformClips && !playbackController.isPlaying
                                && editorStore.interaction == nil && gestureOwnership.activeIntent == nil)
                    }
                }
                .frame(height: max(contentHeight - bandHeight, 1))
                if showsClipWaveforms {
                    Rectangle()
                        .fill(Color.clear)
                        .frame(height: bandHeight)
                        .overlay(alignment: .top) {
                            Rectangle().fill(EditorTheme.chrome(0.10)).frame(height: 0.5)
                        }
                }
            }
            // Film and waveform swap in sequence: the outgoing layer is
            // gone before the other arrives, so the picture never shows
            // through the growing waveform.
            // 画面 → 波形: the frames lift away and soften, then the
            // sound rises to fill the clip. 波形 → 画面 runs backwards: the
            // sound sinks into its band and the frames settle down into place.
            .opacity(usesWaveformClips ? 0 : 1)
            if usesWaveformClips && !showsClipWaveforms {
                // Waveform view of a silent recording: say so instead of
                // leaving an empty box that looks unfinished.
                HStack(spacing: 5) {
                    AppLineIcon(kind: .waveform, size: 12)
                    Text("没有声音")
                        .font(.appUI(size: 12, weight: .medium))
                }
                .foregroundStyle(EditorTheme.secondaryText)
                .lineLimit(1)
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
            .animation(EditorSwapTiming.crossfade, value: usesWaveformClips)
            .overlay(alignment: .top) {
                if segment.media == nil, let color = RecordingSourcePresentation.color(segment.sourceID, in: editorStore.previewProject) {
                    Rectangle().fill(color).frame(height: 3).allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(EditorTimelineClipGeometry.contentInset)
            // Mockup: the main track is the one picture lane; selection is
            // the accent frame and end handles, hover only brightens.
            .brightness(emphasis == .hovered ? 0.03 : 0)
            .overlay {
                EditorTimelineClipSelectionChrome(cornerRadius: 8, emphasis: emphasis, width: width)
            }
    }

    /// Mockup `.mc .nm`: the piece's name on a dark chip at the top left.
    /// `sourceOrdinal` is counted once for the whole lane. Asking each chip to
    /// work out its own place rebuilt the lane's segment array and rescanned it
    /// per clip on every body pass, so the cost grew with the number of clips —
    /// which is why importing a second recording made dragging and zooming the
    /// timeline visibly worse.
    func primarySegmentNameChip(index: Int, segment: ResolvedRecordingSegment,
                                segmentsCount: Int, sourceOrdinal: Int?) -> some View {
        let project = editorStore.previewProject
        let color = RecordingSourcePresentation.color(segment.sourceID, in: project)
        let title = color == nil
            ? (segmentsCount == 1 ? appLocalized("屏幕录制") : String(format: appLocalized("第 %lld 段"), Int64(index + 1)))
            : String(format: appLocalized("%@ · 第 %ld 段"),
                     RecordingSourcePresentation.name(segment.sourceID, in: project),
                     Int64(sourceOrdinal ?? (index + 1)))
        return HStack(spacing: 5) {
            if let color {
                RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 7, height: 7)
                    .overlay { RoundedRectangle(cornerRadius: 2.5).strokeBorder(.white.opacity(0.55), lineWidth: 1) }
            }
            Text(title).lineLimit(1)
        }
        .font(.appUI(size: color == nil ? 11.5 : 11, weight: .medium)).foregroundStyle(.white)
        .padding(.horizontal, 6).frame(height: color == nil ? 18 : 17)
        .background(Color.black.opacity(color == nil ? 0.28 : 0.32), in: RoundedRectangle(cornerRadius: 5))
        .padding(.leading, color == nil ? 7 : 6).padding(.top, 6)
        .opacity(usesWaveformClips ? 0 : 1).allowsHitTesting(false).accessibilityHidden(true)
    }

    /// A small, quiet length tag in the clip's corner: "4.7s" instead of a
    /// heavy "0:04.69" pill sitting on the picture.
    private func primaryDurationBadge(_ duration: TimeInterval) -> some View {
        Text(timelineClipLength(duration))
            .font(.appUI(size: 10, weight: .semibold)).monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(usesWaveformClips ? EditorTheme.secondaryText : .white)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(usesWaveformClips ? EditorTheme.panelRaised : .black.opacity(0.64), in: Capsule())
            .animation(EditorSwapTiming.crossfade, value: usesWaveformClips)
            .accessibilityHidden(true)
    }

    func primarySegmentTitle(
        index: Int,
        segmentsCount: Int
    ) -> String {
        segmentsCount == 1 ? appLocalized("屏幕片段") : String(format: appLocalized("片段 %d"), index + 1)
    }



    func primarySegmentView(
        index: Int,
        segment: ResolvedRecordingSegment,
        segmentsCount: Int,
        sourceOrdinal: Int?,
        startX: CGFloat,
        segmentWidth: CGFloat,
        isSelected: Bool,
        emphasis: EditorTimelineClipEmphasis,
        laneWidth: CGFloat,
        duration: TimeInterval,
        filmstripDocumentRange: ClosedRange<CGFloat>
    ) -> some View {
        let isMoving = primaryReorderDraft?.segmentIDs.contains(segment.id) == true || draggedPrimarySegmentID == segment.id
        let floatingOffset = primaryFloatingTranslation(for: segment.id, width: laneWidth, duration: duration)
        let filmstripOrigin = startX + EditorTimelineClipGeometry.contentInset + floatingOffset
        let filmstripVisibleRange = (filmstripDocumentRange.lowerBound - filmstripOrigin)...(filmstripDocumentRange.upperBound - filmstripOrigin)
        let viewport = clampedTimelineVisibleDocumentRange(width: laneWidth)
        let filmstripPriorityRange = (viewport.lowerBound - filmstripOrigin)...(viewport.upperBound - filmstripOrigin)
        let hitRange = EditorTimelineClipGeometry.interactionRange(
            segmentOriginX: startX + floatingOffset,
            segmentWidth: segmentWidth,
            documentRange: filmstripDocumentRange
        )
        let hitWidth = hitRange.upperBound - hitRange.lowerBound
        return ZStack(alignment: .topLeading) {
            primarySegmentLabel(
                segment: segment,
                height: primaryVideoHeight,
                width: segmentWidth,
                emphasis: emphasis,
                filmstripVisibleRange: filmstripVisibleRange,
                filmstripPriorityRange: filmstripPriorityRange
            )
            .frame(width: segmentWidth, height: primaryVideoHeight)
            .allowsHitTesting(false)

            if segment.media == nil, segmentWidth > 72 {
                primarySegmentNameChip(index: index, segment: segment,
                                       segmentsCount: segmentsCount, sourceOrdinal: sourceOrdinal)
            }

            // One fixed hit surface owns the press through release. The former
            // body/handle stacks centered the smaller body inside the full clip,
            // shifting the edge targets and letting a move steal a trim.
            Color.clear
                .frame(width: hitWidth, height: primaryVideoHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(primarySegmentPointerGesture(segment: segment, laneWidth: laneWidth, duration: duration))
                .contextMenu {
                    EditorDeferredMenuContent { primarySegmentContextMenu(segment: segment) }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(point):
                        hoveredPrimarySegmentID = segment.id
                        let localX = point.x + hitRange.lowerBound
                        if primaryPointerSession == nil, !isOptionHeld, !isCutToolActive {
                            let edge = primaryTrimEdge(at: localX, segmentWidth: segmentWidth)
                            let target: NSCursor = edge == nil ? .arrow : .resizeLeftRight
                            if NSCursor.current != target { target.set() }
                        }
                    case .ended:
                        if hoveredPrimarySegmentID == segment.id { hoveredPrimarySegmentID = nil }
                        if primaryPointerSession == nil, !isOptionHeld, !isCutToolActive,
                           NSCursor.current != .arrow { NSCursor.arrow.set() }
                    }
                }
                .offset(x: hitRange.lowerBound)

        }
        .frame(width: segmentWidth, height: primaryVideoHeight, alignment: .topLeading)
        .contentShape(.interaction, Path(CGRect(
            x: hitRange.lowerBound, y: 0,
            width: hitWidth, height: primaryVideoHeight
        )))
        .editorClipDragFeedback(isMoving, radius: 8)
        .offset(x: startX + floatingOffset, y: draggedPrimarySegmentID == segment.id ? primaryVisualTransferOffsetY : 0)
        .transition(.identity)
        .zIndex(isMoving ? 10 : isSelected ? 3 : emphasis == .hovered ? 1 : 0)
        .help(segment.sourceID == RecordingSource.primaryID || segment.media != nil
            ? "主片段 \(index + 1) · \(timelineTimestamp(segment.outputDuration)) · ⇧ 连选 · ⌘ 增减选择 · ⌥ 单击切分"
            : "\(RecordingSourcePresentation.name(segment.sourceID, in: editorStore.project)) · \(timelineTimestamp(segment.sourceStart)) – \(timelineTimestamp(segment.sourceEnd))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            primarySegmentTitle(
                index: index,
                segmentsCount: segmentsCount
            )
        )
        .accessibilityValue(timelineTimestamp(segment.outputDuration))
        .accessibilityAddTraits(
            isSelected ? [.isButton, .isSelected] : .isButton
        )
        .accessibilityAction {
            selectPrimarySegment(segment.id)
        }
        .accessibilityIdentifier("editor.timeline.primary.segment.\(segment.id.uuidString)")
    }

    /// Each clip's place within its own recording, counted once for the lane.
    func primarySourceOrdinals(_ segments: [ResolvedRecordingSegment]) -> [UUID: Int] {
        var ordinals: [UUID: Int] = [:]
        var seen: [UUID: Int] = [:]
        for segment in segments where segment.media == nil {
            let next = (seen[segment.sourceID] ?? 0) + 1
            seen[segment.sourceID] = next
            ordinals[segment.id] = next
        }
        return ordinals
    }

    func mainClipTimeline(width: CGFloat, duration: TimeInterval) -> some View {
        let segments = primaryDisplaySegments
        let ordinals = primarySourceOrdinals(segments)
        // Splitting selects the new right-hand piece. Keep that target alive
        // even while the native viewport is attaching or changing bounds.
        let retainedIDs = Set([selectedPrimarySegmentID, draggedPrimarySegmentID,
                           primaryTrimDraft?.segmentID, primaryRetimeDraft?.segmentID]
            .compactMap { $0 }).union(primaryReorderDraft?.segmentIDs ?? [])
        let retainedSegmentIndices = retainedIDs.compactMap { id in
            segments.firstIndex(where: { $0.id == id })
        }
        let visibleTimeRange = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: clampedTimelineVisibleDocumentRange(width: width)
        )
        let filmstripDocumentRange = EditorTimelineViewportPresentation.bufferedDocumentRange(
            documentWidth: width,
            visibleRange: clampedTimelineVisibleDocumentRange(width: width)
        )
        let visibleSegmentIndices = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: segments,
            timeRange: visibleTimeRange,
            startTime: \.outputStart,
            endTime: \.outputEnd,
            retainingIndices: retainedSegmentIndices
        )
        // Keep the view (and its hover/filmstrip state) with the clip when a
        // split, removal or reorder changes its slot in the timeline.
        let visibleSegments = visibleSegmentIndices.map { (index: $0, clip: segments[$0]) }
        return ZStack(alignment: .topLeading) {
            timelineLaneSurface(
                isFocused: focusedTimelineLane == .primary
            )
            if let draft = primaryReorderDraft, primaryVisualTransferTarget == nil {
                let scale = width / max(duration, 0.001)
                let slot = draft.movingSegments.reduce(0) { $0 + $1.outputDuration }
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(EditorTheme.accent.opacity(0.09))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(EditorTheme.accent.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }
                    .frame(width: max(1, slot * scale), height: primaryVideoHeight)
                    .offset(x: draft.insertionTime * scale)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            ForEach(visibleSegments, id: \.clip.id) { item in
                let index = item.index
                let segment = item.clip
                let startX = CGFloat(segment.outputStart / max(duration, 0.001)) * width
                let segmentWidth = max(
                    CGFloat(segment.outputDuration / max(duration, 0.001)) * width,
                    1
                )
                let isSelected = editorStore.scenePresetPreviewSegmentIDs?.contains(segment.id) ?? selectedPrimarySegmentIDs.contains(segment.id)
                let isHovered = hoveredPrimarySegmentID == segment.id
                let isEditing = primaryReorderDraft?.segmentIDs.contains(segment.id) == true
                    || primaryTrimDraft?.segmentID == segment.id
                    || primaryRetimeDraft?.segmentID == segment.id
                let emphasis = EditorTimelineClipEmphasis.resolve(
                    isEditing: isEditing,
                    isSelected: isSelected,
                    isHovered: isHovered
                )

                primarySegmentView(
                    index: index,
                    segment: segment,
                    segmentsCount: segments.count,
                    sourceOrdinal: ordinals[segment.id],
                    startX: startX,
                    segmentWidth: segmentWidth,
                    isSelected: isSelected,
                    emphasis: emphasis,
                    laneWidth: width,
                    duration: duration,
                    filmstripDocumentRange: filmstripDocumentRange
                )
            }

            if showsClipWaveforms {
                clipAudioWaveformOverlay(width: width, duration: duration)
                    .allowsHitTesting(false)
                    .zIndex(15)
            }

            if let cue = primarySeamCue {
                TimelineSeamFlash(kind: cue.kind)
                    .frame(width: 2, height: primaryVideoHeight)
                    .offset(x: cue.time / max(duration, 0.001) * width - 1)
                    .id(cue.id)
                    .zIndex(32)
                    .task(id: cue.id) {
                        try? await Task.sleep(for: .milliseconds(250))
                        if !Task.isCancelled, primarySeamCue?.id == cue.id { primarySeamCue = nil }
                    }
            }
            primarySeams(width: width, duration: duration)
                .allowsHitTesting(false)

            ForEach(visibleSegments, id: \.clip.id) { item in
                let segment = item.clip
                let segmentWidth = CGFloat(segment.outputDuration / max(duration, 0.001)) * width
                if editorStore.scenePresetPreviewSegmentIDs?.contains(segment.id) == true, segmentWidth > 80 {
                    Text("待应用").font(.appUI(size: 10, weight: .medium))
                        .foregroundStyle(EditorTheme.accent).padding(.horizontal, 5).padding(.vertical, 2)
                        .background(EditorTheme.panelRaised, in: RoundedRectangle(cornerRadius: 4))
                        .offset(x: CGFloat(segment.outputStart / max(duration, 0.001)) * width + segmentWidth - 48, y: 8)
                        .zIndex(31).allowsHitTesting(false)
                } else if segmentWidth > 64 {
                    primaryDurationBadge(segment.outputDuration)
                        .frame(width: 56, alignment: .trailing)
                        .offset(x: CGFloat(segment.outputStart / max(duration, 0.001)) * width
                            + segmentWidth - 64
                            + primaryFloatingTranslation(for: segment.id, width: width, duration: duration),
                            y: 8 + (draggedPrimarySegmentID == segment.id ? primaryVisualTransferOffsetY : 0))
                        .zIndex(30)
                        .allowsHitTesting(false)
                }
            }

        }
        .padding(.vertical, 6)
        .frame(width: width, height: primaryTimelineHeight, alignment: .leading)
    }
}
