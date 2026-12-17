import AppKit
import RecorderCore
import SwiftUI

/// Evaluating a clip builds filmstrip, hover, menu and accessibility views.
/// Keep the builder lazy: a change elsewhere in the lane should compare only
/// its value inputs. The clip's own observed dependencies remain live.
struct EditorTimelineCell<Key: Equatable & Sendable, Content: View>: View, Equatable {
    nonisolated let key: Key
    @ViewBuilder let content: () -> Content
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}

private struct PrimaryLaneLayout: Equatable {
    let count: Int
    let height: CGFloat
    let duration: TimeInterval
    let waveform: Bool
    let showsWaveforms: Bool
    let enablesFrames: Bool
}

private struct PrimaryCellKey: Equatable {
    // A slot change elsewhere must not recreate the mounted filmstrips.
    // Keep the actual gesture and label inputs in the key, including timing.
    let segment: ResolvedRecordingSegment
    var id: UUID { segment.id }
    let ordinal: Int?
    let picture: EditorMediaInput?
    let layout: PrimaryLaneLayout
    /// A fully visible clip fills its proposed width. Only the clipped edges
    /// of long segments require explicit local coordinates.
    let hitRange: ClosedRange<CGFloat>?
    let priorityRange: ClosedRange<CGFloat>?
    let index: Int
    let editing: Bool
    let moving: Bool
    let showsName: Bool
    let showsDuration: Bool
    let presetPreview: Bool
    let showsHandles: Bool
}

private struct PrimaryCellPlacement: Identifiable {
    let key: PrimaryCellKey
    let frame: CGRect
    var id: UUID { key.id }
}

extension EditorTimelineView {
    func primarySegmentLabel(
        segment: ResolvedRecordingSegment,
        picture: EditorMediaInput?,
        height: CGFloat,
        showsHandles: Bool,
        emphasis: EditorTimelineClipEmphasis,
        usesWaveformClips: Bool, showsClipWaveforms: Bool, enablesFrames: Bool,
        filmstripVisibleRange: ClosedRange<CGFloat>?,
        filmstripPriorityRange: ClosedRange<CGFloat>?
    ) -> some View {
        let contentHeight = max(height - EditorTimelineClipGeometry.contentInset * 2, 1)
        let bandHeight = showsClipWaveforms
            ? contentHeight * EditorTimelineClipGeometry.waveformBandFraction : 0
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(EditorTimelineHue.primary.clipFill(emphasis))
            VStack(spacing: 0) {
                // Keep the filmstrip's identity and decoded frames across
                // mode changes. The audio band never covers the picture.
                Group {
                    if let media = segment.media {
                        // An inserted video shows its own frames, tinted as video.
                        InsertedMediaFilmstrip(media: media, input: picture, sourceStart: segment.sourceStart,
                                               sourceDuration: segment.sourceDuration,
                                               visibleRange: filmstripVisibleRange,
                                               priorityRange: filmstripPriorityRange,
                                               isEnabled: enablesFrames)
                    } else {
                        EditorTimelineFilmstrip(mediaSession: mediaSession, sourceID: segment.sourceID,
                            sourceStart: segment.sourceStart, sourceDuration: segment.sourceDuration,
                            visibleRange: filmstripVisibleRange,
                            priorityRange: filmstripPriorityRange,
                            isEnabled: enablesFrames)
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
                    TimelineGlyph(kind: .wave, size: 12)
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
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(EditorTimelineClipGeometry.contentInset)
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(emphasis == .hovered ? 0.065 : 0))
                    .animation(.easeOut(duration: 0.12), value: emphasis)
                EditorTimelineClipSelectionChrome(cornerRadius: 8, emphasis: emphasis, showsHandles: showsHandles,
                                                  primary: true)
            }
            .background {
                // Thin layers give the raised edge depth without filtering a
                // filmstrip which can be many thousands of pixels wide.
                if emphasis == .selected || emphasis == .editing {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(EditorTheme.chrome(0.08)).offset(y: 1.5)
                }
            }
    }

    /// Mockup `.mc .nm`: the piece's name on a dark chip at the top left.
    /// `sourceOrdinal` is counted once for the whole lane. Asking each chip to
    /// work out its own place rebuilt the lane's segment array and rescanned it
    /// per clip on every body pass, so the cost grew with the number of clips —
    /// which is why importing a second recording made dragging and zooming the
    /// timeline visibly worse.
    func primaryTitle(index: Int, segment: ResolvedRecordingSegment,
                      segmentsCount: Int, sourceOrdinal: Int?) -> (String, Color?) {
        let project = editorStore.previewProject
        let color = segment.media == nil ? RecordingSourcePresentation.color(segment.sourceID, in: project) : nil
        let title = segment.media?.name ?? (color == nil
            ? (segmentsCount == 1 ? appLocalized("屏幕录制") : String(format: appLocalized("第 %lld 段"), Int64(index + 1)))
            : String(format: appLocalized("%@ · 第 %ld 段"),
                     RecordingSourcePresentation.name(segment.sourceID, in: project),
                     Int64(sourceOrdinal ?? (index + 1))))
        return (title, color)
    }

    func primarySegmentNameChip(index: Int, segment: ResolvedRecordingSegment,
                                segmentsCount: Int, sourceOrdinal: Int?) -> some View {
        let (title, color) = primaryTitle(index: index, segment: segment,
                                          segmentsCount: segmentsCount, sourceOrdinal: sourceOrdinal)
        return HStack(spacing: 5) {
            if segment.media?.stillRole == .freeze {
                AppLineIcon(kind: .freezeFrame, size: 11)
            } else {
                TimelineGlyph(kind: segment.media?.motionPath != nil ? .spark :
                              (segment.media?.imagePath != nil ? .picture : .video), size: 12)
            }
            if let color {
                RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 7, height: 7)
                    .overlay { RoundedRectangle(cornerRadius: 2.5).strokeBorder(.white.opacity(0.55), lineWidth: 1) }
            }
            Text(title).lineLimit(1)
        }
        .font(.appUI(size: 11, weight: .medium)).foregroundStyle(.white)
        .padding(.horizontal, 6).frame(height: 19)
        .background(Color.black.opacity(0.53), in: RoundedRectangle(cornerRadius: 5))
        .padding(.leading, 6).padding(.top, 6)
        .opacity(usesWaveformClips ? 0 : 1).allowsHitTesting(false).accessibilityHidden(true)
    }

    /// A small, quiet length tag in the clip's corner: "4.7s" instead of a
    /// heavy "0:04.69" pill sitting on the picture.
    private func primaryDurationBadge(_ duration: TimeInterval) -> some View {
        Text(timelineClipLength(duration))
            .font(.appUI(size: 11, weight: .semibold)).monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(usesWaveformClips ? EditorTheme.secondaryText : .white)
            .padding(.horizontal, 5).frame(height: 19)
            .background(usesWaveformClips ? EditorTheme.panelRaised : .black.opacity(0.56), in: RoundedRectangle(cornerRadius: 5))
            .animation(EditorSwapTiming.crossfade, value: usesWaveformClips)
            .accessibilityHidden(true)
    }

    func primarySegmentTitle(
        index: Int,
        segmentsCount: Int
    ) -> String {
        segmentsCount == 1 ? appLocalized("屏幕片段") : String(format: appLocalized("片段 %d"), index + 1)
    }

    private func pictureOverview(
        _ band: TimelinePictureOverview.Band,
        segments: [ResolvedRecordingSegment], lane: PrimaryLaneLayout,
        inputs: [String: EditorMediaInput]?
    ) -> some View {
        let inset = EditorTimelineClipGeometry.contentInset
        let height = max(lane.height - inset * 2, 1)
        let filmHeight = height * (lane.showsWaveforms ? 1 - EditorTimelineClipGeometry.waveformBandFraction : 1)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(EditorTimelineHue.primary.clipFill(.idle))
            ForEach(band.tiles) { tile in
                let clip = segments[tile.index]
                Group {
                    if let media = clip.media {
                        InsertedMediaFilmstrip(media: media, input: inputs?[media.timelinePicturePath],
                            sourceStart: clip.sourceStart, sourceDuration: clip.sourceDuration,
                            visibleRange: nil, priorityRange: nil, isEnabled: lane.enablesFrames)
                    } else {
                        EditorTimelineFilmstrip(mediaSession: mediaSession, sourceID: clip.sourceID,
                            sourceStart: clip.sourceStart, sourceDuration: clip.sourceDuration,
                            visibleRange: nil, priorityRange: nil, isEnabled: lane.enablesFrames)
                    }
                }
                .frame(width: tile.width, height: filmHeight)
                .opacity(lane.waveform ? 0 : 1)
                .offset(x: tile.start)
            }
            // Every cut is visible, even across sources that cannot merge.
            Path { path in
                for x in band.cuts {
                    path.addRect(CGRect(x: x - 0.4, y: 0, width: 0.8, height: 6))
                }
            }
            .fill(EditorTheme.panelSurface.opacity(0.90))
            if lane.waveform && !lane.showsWaveforms && band.width >= 110 {
                Text("没有声音")
                    .font(EditorTypography.controlLabel)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: band.width, height: height)
            }
        }
        .frame(width: band.width, height: height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: min(8, band.width / 4), style: .continuous))
        .offset(x: band.start, y: inset)
        .animation(EditorSwapTiming.crossfade, value: lane.waveform)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func clipHelp(_ segment: ResolvedRecordingSegment, index: Int) -> String {
        if segment.sourceID == RecordingSource.primaryID || segment.media != nil {
            return String(format: appLocalized("主片段 %lld · %@ · ⇧ 连选 · ⌘ 增减选择 · ⌥ 单击切分"),
                          Int64(index + 1), timelineTimestamp(segment.outputDuration))
        }
        let name = RecordingSourcePresentation.name(segment.sourceID, in: editorStore.project)
        return "\(name) · \(timelineTimestamp(segment.sourceStart)) – \(timelineTimestamp(segment.sourceEnd))"
    }

    private func hoverClip(_ segment: ResolvedRecordingSegment?, localX: CGFloat, duration: TimeInterval) {
        hoveredPrimarySegmentID = segment?.id
        guard primaryPointerSession == nil, !isOptionHeld, timelineTool == .select else { return }
        let edge = segment.flatMap {
            primaryTrimEdge(at: localX, segmentWidth: max($0.outputDuration / max(duration, 0.001) * primaryInteractionWidth, 1))
        }
        let target: NSCursor = edge == nil ? .arrow : .resizeLeftRight
        if NSCursor.current != target { target.set() }
    }

    // Keep a single, stable gesture when a trim or pickup moves a clip out
    // of the shared filmstrip mid-drag. Empty space never intercepts clicks.
    private func overviewInteractions(
        _ overview: TimelinePictureOverview, drawn: [TimelineFilmstripRow.Cell],
        segments: [ResolvedRecordingSegment],
        positions: [UUID: Int], width: CGFloat, lane: PrimaryLaneLayout
    ) -> some View {
        let scale = width / max(lane.duration, 0.001)
        let indices = (overview.bands.flatMap { Array($0.range) } + drawn.map(\.index)).sorted()
        let shared = overview.compact.union(drawn.map { $0.segment.id })
        let hit = Path { path in
            for band in overview.bands {
                path.addRect(CGRect(x: band.start, y: 0, width: band.width, height: lane.height))
            }
            for cell in drawn {
                path.addRect(CGRect(x: cell.segment.outputStart * scale, y: 0, width: cell.frame.width, height: lane.height))
            }
        }
        let hovered = shared.isEmpty ? nil : hoveredPrimarySegmentID.flatMap {
            shared.contains($0) ? positions[$0] : nil
        }
        let selected = shared.isEmpty ? [] : editorStore.scenePresetPreviewSegmentIDs ?? selectedPrimarySegmentIDs
        func frame(_ index: Int) -> CGRect {
            let clip = segments[index]
            return CGRect(x: clip.outputStart * scale, y: 0,
                          width: max(1, clip.outputDuration * scale), height: lane.height)
        }
        return ZStack(alignment: .topLeading) {
            if let hovered, !selected.contains(segments[hovered].id) {
                let box = frame(hovered)
                RoundedRectangle(cornerRadius: min(8, box.width / 4), style: .continuous)
                    .fill(Color.white.opacity(0.18))
                    .overlay {
                        EditorTimelineClipSelectionChrome(cornerRadius: 8, emphasis: .hovered,
                            showsHandles: box.width >= TimelineTrimGrip.minimumInsideWidth, primary: true)
                    }
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX)
                    .allowsHitTesting(false)
            }
            let selection = Path { path in
                for id in selected where shared.contains(id) {
                    if let index = positions[id] { path.addRect(frame(index)) }
                }
            }
            selection.fill(EditorTheme.accent.opacity(0.42))
            selection.stroke(EditorTheme.accent, lineWidth: 1)
        }
        .frame(width: width, height: lane.height, alignment: .topLeading)
        .contentShape(.interaction, hit)
        .gesture(primarySegmentPointerGesture(segment: nil, duration: lane.duration))
        .contextMenu {
            EditorDeferredMenuContent {
                // A right-click can arrive without a preceding hover (e.g.
                // immediately after zooming). The mouse-down monitor records
                // the time before AppKit builds the menu.
                if let time = clipboardContextTime, let clip = timelineMap?.segment(atOutputTime: time),
                   shared.contains(clip.id) {
                    primarySegmentContextMenu(segment: clip)
                } else if let hovered {
                    primarySegmentContextMenu(segment: segments[hovered])
                }
            }
        }
        .onContinuousHover { phase in
            if case let .active(point) = phase, hit.contains(point),
               let clip = timelineMap?.segment(atOutputTime: point.x / scale),
               shared.contains(clip.id) {
                hoverClip(clip, localX: point.x - clip.outputStart * scale, duration: lane.duration)
            } else if let id = hoveredPrimarySegmentID, shared.contains(id) {
                hoverClip(nil, localX: 0, duration: lane.duration)
            }
        }
        .help(hovered.map { clipHelp(segments[$0], index: $0) } ?? "")
        .accessibilityRepresentation {
            ZStack(alignment: .topLeading) {
                ForEach(indices, id: \.self) { index in
                    let clip = segments[index]
                    let rect = frame(index)
                    Button(primarySegmentTitle(index: index, segmentsCount: segments.count)) {
                        selectPrimarySegment(clip.id)
                    }
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX)
                    .accessibilityValue(timelineTimestamp(clip.outputDuration))
                    .accessibilityAddTraits(selected.contains(clip.id) ? .isSelected : [])
                    .accessibilityIdentifier("editor.timeline.primary.segment.\(clip.id.uuidString)")
                }
            }
            .frame(width: width, height: lane.height, alignment: .topLeading)
        }
    }

    private func primarySegmentView(key: PrimaryCellKey) -> some View {
        let segment = key.segment
        let segmentsCount = key.layout.count
        let sourceOrdinal = key.ordinal
        let duration = key.layout.duration
        let primaryVideoHeight = key.layout.height
        let index = key.index, isMoving = key.moving
        let isSelected = editorStore.primaryHighlights[segment.id]
        let emphasis = EditorTimelineClipEmphasis.resolve(
            isEditing: key.editing, isSelected: isSelected, isHovered: primaryHover[segment.id]
        )
        let hitStart = key.hitRange?.lowerBound ?? 0
        let inset = EditorTimelineClipGeometry.contentInset
        let filmstripVisibleRange = key.hitRange.map { ($0.lowerBound - inset)...($0.upperBound - inset) }
        let filmstripPriorityRange = key.priorityRange.map { ($0.lowerBound - inset)...($0.upperBound - inset) }
        let hitWidth = key.hitRange.map { $0.upperBound - $0.lowerBound }
        return ZStack(alignment: .topLeading) {
            primarySegmentLabel(
                segment: segment,
                picture: key.picture,
                height: primaryVideoHeight,
                showsHandles: key.showsHandles,
                emphasis: key.editing && !key.moving ? .idle : emphasis,
                usesWaveformClips: key.layout.waveform, showsClipWaveforms: key.layout.showsWaveforms,
                enablesFrames: key.layout.enablesFrames,
                filmstripVisibleRange: filmstripVisibleRange,
                filmstripPriorityRange: filmstripPriorityRange
            )
            .frame(height: primaryVideoHeight)
            .allowsHitTesting(false)

            let labelInset = max(0, key.priorityRange?.lowerBound ?? 0)
            if key.showsName {
                primarySegmentNameChip(index: index, segment: segment,
                                       segmentsCount: segmentsCount, sourceOrdinal: sourceOrdinal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .padding(.leading, labelInset)
                    .padding(.trailing, 64)
            }

            if key.showsDuration {
                Group {
                    if key.presetPreview {
                        Text("待应用").font(.appUI(size: 10, weight: .medium))
                            .foregroundStyle(EditorTheme.accent).padding(.horizontal, 5).padding(.vertical, 2)
                            .background(EditorTheme.panelRaised, in: RoundedRectangle(cornerRadius: 4))
                    } else {
                        primaryDurationBadge(segment.outputDuration)
                    }
                }
                .padding(.trailing, 6).padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .allowsHitTesting(false)
            }

            // One fixed hit surface owns the press through release. The former
            // body/handle stacks centered the smaller body inside the full clip,
            // shifting the edge targets and letting a move steal a trim.
            Color.clear
                .frame(width: hitWidth, height: primaryVideoHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(primarySegmentPointerGesture(segment: segment, duration: duration))
                .contextMenu {
                    EditorDeferredMenuContent { primarySegmentContextMenu(segment: segment) }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(point):
                        hoverClip(segment, localX: point.x + hitStart, duration: duration)
                    case .ended:
                        if hoveredPrimarySegmentID == segment.id { hoverClip(nil, localX: 0, duration: duration) }
                    }
                }
                .offset(x: hitStart)

        }
        .frame(height: primaryVideoHeight, alignment: .topLeading)
        .editorClipDragFeedback(isMoving, radius: 8)
        .transition(.identity)
        .help(clipHelp(segment, index: index))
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

    func mainClipTimeline(width: CGFloat, duration: TimeInterval) -> some View {
        let segments = primaryDisplaySegments
        let started = EditorUpdateDiagnostics.shared?.start()
        defer { EditorUpdateDiagnostics.shared?.record(.primaryViewport, since: started) }
        let index = derivedPresentationCache.primaryIndex(for: segments)
        let ordinals = index.ordinals
        // Splitting selects the new right-hand piece. Keep that target alive
        // even while the native viewport is attaching or changing bounds.
        let trimmedID = gestureOwnership.primaryEdgeID
        let retainedIDs = Set([offscreenPrimaryID, draggedPrimarySegmentID, trimmedID]
            .compactMap { $0 }).union(primaryReorderDraft?.segmentIDs ?? [])
        let retainedSegmentIndices = retainedIDs.compactMap { id in
            index.positions[id]
        }
        let viewport = clampedTimelineVisibleDocumentRange(width: width)
        let visibleTimeRange = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: viewport
        )
        let filmstripDocumentRange = EditorTimelineViewportPresentation.bufferedDocumentRange(
            documentWidth: width,
            visibleRange: viewport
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
        let primaryVideoHeight = self.primaryVideoHeight
        let lane = PrimaryLaneLayout(count: segments.count,
            height: primaryVideoHeight, duration: duration,
            waveform: usesWaveformClips, showsWaveforms: showsClipWaveforms,
            // A press no longer changes the frame request of every visible
            // clip. Existing cached tiles and in-flight loads stay in place.
            enablesFrames: !usesWaveformClips && !playbackController.isPlaying)
        let previewIDs = editorStore.scenePresetPreviewSegmentIDs
        let movingIDs = primaryReorderDraft?.segmentIDs
        let compensation = primaryPickedUp ? 0 : (primaryReorderDraft?.floatingOffset ?? 0) * width / max(duration, 0.001)
        let draggedID = draggedPrimarySegmentID
        let inputs = timelineFiles?.inputs
        let overview = TimelinePictureOverview(
            segments: segments, visible: Array(visibleSegmentIndices),
            pointsPerSecond: width / max(duration, 0.001),
            excluding: retainedIDs
        )
        let scale = width / max(duration, 0.001)
        let window = TimelineLaneWindow(documentWidth: width, viewport: viewport, scale: scale)
        let many = segments.count >= 12 && movingIDs == nil && draggedID == nil && recordingDropPreview.gap == nil
        // Multiple selected cuts only need the shared outline while idle.
        // Keep an individually selected clip and live trim targets editable.
        let active = many && selectedPrimarySegmentIDs.count == 1 ? selectedPrimarySegmentIDs : []
        let drawn = visibleSegments.compactMap { item -> TimelineFilmstripRow.Cell? in
            let clip = item.clip
            guard many, !overview.compact.contains(clip.id), !retainedIDs.contains(clip.id),
                  !active.contains(clip.id) else { return nil }
            let box = window.frame(start: clip.outputStart, duration: clip.outputDuration,
                                   minimum: 1, height: primaryVideoHeight)
            // A few very long cuts are cheaper to keep on their independent,
            // clipped filmstrips. They can span hours at maximum zoom.
            guard box.width <= 512 else { return nil }
            let input: EditorMediaInput?
            let offset: TimeInterval
            if let media = clip.media {
                input = inputs?[media.timelinePicturePath]
                offset = 0
            } else {
                input = mediaSession.prepared?.request.screenInput(for: clip.sourceID)
                offset = mediaSession.prepared?.plan.sources[clip.sourceID]?.videoRange.start ?? 0
            }
            let name = box.width >= 116 ? primaryTitle(index: item.index, segment: clip,
                segmentsCount: segments.count, sourceOrdinal: ordinals[clip.id]) : nil
            return .init(index: item.index, segment: clip, frame: box, input: input, offset: offset,
                         name: name?.0, tint: name?.1, duration: box.width >= 58 ? timelineClipLength(clip.outputDuration) : nil)
        }
        let drawnIDs = Set(drawn.map(\.index))
        let cells = visibleSegments.compactMap { item -> PrimaryCellPlacement? in
            guard !drawnIDs.contains(item.index), !overview.compact.contains(item.clip.id) else { return nil }
            let id = item.clip.id
            let reordered = movingIDs?.contains(id) == true
            let trimming = trimmedID == id
            let offset = CGSize(width: reordered ? compensation : primaryLiftOffset(for: id),
                height: draggedID == id ? primaryVisualTransferOffsetY : 0)
            // A moving viewport should invalidate only newly exposed clips
            // and the clipped edges of long ones. Keep both ranges clip-local.
            let startX = CGFloat(item.clip.outputStart / max(duration, 0.001)) * width
            let segmentWidth = max(CGFloat(item.clip.outputDuration / max(duration, 0.001)) * width, 1)
            func clippedRange(_ range: ClosedRange<CGFloat>) -> ClosedRange<CGFloat>? {
                let local = EditorTimelineClipGeometry.interactionRange(
                    segmentOriginX: startX + offset.width, segmentWidth: segmentWidth, documentRange: range
                )
                if local.lowerBound == 0 && local.upperBound == segmentWidth { return nil }
                return local.upperBound == local.lowerBound ? 0...0 : local
            }
            let key = PrimaryCellKey(
                segment: item.clip, ordinal: ordinals[id], picture: item.clip.media.flatMap { inputs?[$0.timelinePicturePath] },
                layout: lane, hitRange: clippedRange(filmstripDocumentRange),
                priorityRange: clippedRange(viewport),
                index: item.index, editing: reordered || trimming,
                moving: reordered || draggedID == id,
                showsName: !trimming && segmentWidth - max(0, viewport.lowerBound - startX - offset.width) >= 116,
                showsDuration: !trimming && segmentWidth >= 58,
                presetPreview: previewIDs?.contains(id) == true && segmentWidth > 80,
                showsHandles: segmentWidth >= TimelineTrimGrip.minimumInsideWidth
            )
            return PrimaryCellPlacement(key: key, frame: CGRect(x: startX + offset.width, y: offset.height,
                                                                width: segmentWidth, height: primaryVideoHeight))
        }
        return ZStack(alignment: .topLeading) {
            // Keep ordinary clicks out of the viewport computation. The set
            // of mounted clips only needs to change for offscreen selection.
            EditorTimelineLaneContent {
                let focusedID = selectedPrimarySegmentID
                let outside = focusedID.flatMap { id -> UUID? in
                    guard let position = index.positions[id] else { return nil }
                    let segment = segments[position]
                    return segment.outputEnd < visibleTimeRange.lowerBound
                        || segment.outputStart > visibleTimeRange.upperBound ? id : nil
                }
                timelineLaneSurface(isFocused: selectedCameraSyncAnchorID == nil && focusedID != nil)
                    .onChange(of: outside, initial: true) { _, id in
                        if offscreenPrimaryID != id { offscreenPrimaryID = id }
                    }
            }
            if let draft = primaryReorderDraft, primaryVisualTransferTarget == nil {
                let scale = width / max(duration, 0.001)
                TimelineReorderSlot(x: draft.insertionTime * scale,
                                    width: max(1, draft.movingDuration * scale), height: primaryVideoHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            ForEach(overview.bands) { band in
                pictureOverview(band, segments: segments, lane: lane, inputs: inputs)
            }
            if !drawn.isEmpty {
                TimelineFilmstripRow(session: mediaSession,
                    content: .init(window: window, cells: drawn, waveformOnly: lane.waveform,
                                   hasWaveform: lane.showsWaveforms, loadFrames: lane.enablesFrames && editorIsActive))
                    .frame(width: window.width, height: primaryVideoHeight)
                    .offset(x: window.origin)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            EditorTimelineLaneContent {
                overviewInteractions(overview, drawn: drawn, segments: segments, positions: index.positions,
                                     width: width, lane: lane)
            }
            ForEach(cells) { cell in
                let hit = cell.key.hitRange ?? 0...cell.frame.width
                EditorTimelineCell(key: cell.key) {
                    primarySegmentView(key: cell.key)
                }
                .equatable()
                .frame(width: cell.frame.width, height: cell.frame.height, alignment: .topLeading)
                .contentShape(.interaction, Path(CGRect(x: hit.lowerBound, y: 0,
                    width: hit.upperBound - hit.lowerBound, height: cell.frame.height)))
                .opacity(primaryPickedUp && cell.key.moving ? 0.24 : 1)
                .timelineSlotOffset(x: cell.frame.minX, y: cell.frame.minY,
                                    reordering: movingIDs != nil && !cell.key.moving)
                .modifier(TimelinePrimaryTravel(translation: $primarySegmentDragTranslation,
                    follows: !primaryPickedUp && movingIDs?.contains(cell.id) == true))
                .modifier(PrimaryCellOrder(id: cell.id, selected: editorStore.primaryHighlights,
                                           hovered: primaryHover, moving: cell.key.moving))
            }

            if showsClipWaveforms {
                clipAudioWaveformOverlay(width: width, duration: duration)
                    .allowsHitTesting(false)
                    .zIndex(15)
                if !primaryPickedUp {
                    floatingPrimaryWaveform(width: width, duration: duration)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .zIndex(22)
                }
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
            primarySeams(width: width, duration: duration, overview: overview)
                .allowsHitTesting(false)

        }
        .padding(.vertical, 6)
        .frame(width: width, height: primaryTimelineHeight, alignment: .leading)
    }
}

/// Layer order belongs on the siblings in the lane, outside their
/// Equatable content. Only the two clips gaining/losing focus are updated.
private struct PrimaryCellOrder: ViewModifier {
    let id: UUID
    let selected: EditorClipMembership
    let hovered: EditorClipMembership
    let moving: Bool

    func body(content: Content) -> some View {
        content.zIndex(moving ? 20 : selected[id] ? 3 : hovered[id] ? 1 : 0)
    }
}

/// Observe the high-frequency mouse translation only on the floating
/// layers. The main viewport updates once per slot crossing.
struct TimelinePrimaryTravel: ViewModifier {
    @Binding var translation: CGFloat
    let follows: Bool

    func body(content: Content) -> some View {
        content.offset(x: follows ? translation : 0)
    }
}

private struct TimelineReorderSlot: View {
    let x: CGFloat
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(EditorTheme.accent.opacity(0.105))
            .overlay(alignment: .leading) {
                Capsule().fill(EditorTheme.accent).frame(width: 2.5)
                    .overlay(alignment: .top) {
                        Circle().fill(EditorTheme.accent).frame(width: 7, height: 7).offset(y: -3)
                    }
            }
            .frame(width: width, height: height)
            .offset(x: x)
            .transaction { $0.animation = nil }
    }
}
