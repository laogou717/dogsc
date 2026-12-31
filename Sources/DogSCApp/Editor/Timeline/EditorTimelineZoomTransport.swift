import AppKit
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

private struct ZoomCellKey: Equatable {
    let segment: TimelineZoomSegment
    let profile: TimelineZoomProfile?
    let index: Int
    let placement: TimelineProjectedClip
    let labelWindow: ClosedRange<CGFloat>?
    let height: CGFloat
    let selected: Bool
    let emphasis: EditorTimelineClipEmphasis
    let moving: Bool
}

extension EditorTimelineView {
    func zoomTimeline(width: CGFloat, duration: TimeInterval) -> some View {
        let segments = timelineZoomSegments
        let viewport = clampedTimelineVisibleDocumentRange(width: width)
        let visibleTimeRange = EditorTimelineViewportPresentation.bufferedTimeRange(
            documentWidth: width,
            duration: duration,
            visibleRange: viewport
        )
        let visibleSegmentIndices = EditorTimelineViewportPresentation.visibleIntervalIndices(
            in: segments,
            timeRange: visibleTimeRange,
            startTime: \.startTime,
            endTime: \.endTime,
            retainingIndices: [
                derivedPresentationCache.zoomSegmentIndex(for: selectedZoomID),
                derivedPresentationCache.zoomSegmentIndex(for: zoomGestureOrigin?.id),
            ].compactMap { $0 }
        )
        let visibleSegments = visibleSegmentIndices.map { (index: $0, clip: segments[$0]) }
        let focused = selectedZoomID
        let group = multiSelection
        let hovered = hoveredZoomID
        let drag = zoomTrackDrag
        let zoomBarHeight = self.zoomBarHeight
        let window = TimelineLaneWindow(documentWidth: width, viewport: viewport, scale: width / max(0.001, duration))
        let compact = segments.count >= 12 && recordingDropPreview.gap == nil && primaryReorderDraft == nil
        let marks = visibleSegments.compactMap { item -> TimelineEffectDrawing.Item? in
            let segment = item.clip
            guard compact, segment.id != focused, !group.contains(.zoom(segment.id)),
                  !isZoomClipEditing(segment.id) else { return nil }
            let frame = window.frame(start: segment.startTime, duration: segment.endTime - segment.startTime,
                                     minimum: 14, height: zoomBarHeight)
            return .init(index: item.index, mark: .zoom(segment, derivedPresentationCache.zoomProfiles[segment.id]),
                         frame: frame)
        }
        let drawn = Set(marks.map(\.index))
        return ZStack(alignment: .leading) {
            timelineLaneSurface(
                isFocused: selectedCameraSyncAnchorID == nil && editorStore.timelineFocus.zoom != nil
            )
            if !marks.isEmpty {
                effectBand(.init(window: window, items: marks), height: zoomBarHeight)
            }
            ForEach(visibleSegments.filter { !drawn.contains($0.index) }, id: \.clip.id) { item in
                let index = item.index
                let segment = item.clip
                let placement = TimelineProjectedClip(start: segment.startTime, end: segment.endTime,
                    scale: width / max(duration, 0.001), minimum: 14, gap: recordingDropPreview.gap)
                let segmentWidth = placement.width
                let isSelected = focused == segment.id || group.contains(.zoom(segment.id))
                let isHovered = hovered == segment.id
                let emphasis = EditorTimelineClipEmphasis.resolve(
                    isEditing: isZoomClipEditing(segment.id), isSelected: isSelected, isHovered: isHovered
                )
                let key = ZoomCellKey(segment: segment, profile: derivedPresentationCache.zoomProfiles[segment.id], index: index,
                    placement: placement, labelWindow: placement.labelWindow(in: viewport), height: zoomBarHeight,
                    selected: isSelected, emphasis: emphasis, moving: drag == .move(segment.id))
                EditorTimelineCell(key: key) {
                    let originTitle = appLocalized(segment.target == .overlayVideo ? "叠加视频" : (segment.origin == .manual ? "手动" : "自动"))
                    let accessibilityValue = String(
                        format: appLocalized("%@ 至 %@，%@ 倍，%@"),
                        timelineTimestamp(segment.startTime), timelineTimestamp(segment.endTime),
                        EditorSliderValueFormat.compact(segment.scale, digits: 1), originTitle
                    )
                    let hue = EditorTimelineHue.zoom
                    ZStack(alignment: .leading) {
                        if let profile = key.profile {
                            let value = EditorSliderValueFormat.compact(segment.scale, unit: "×", digits: 2)
                            let labelWidth = key.labelWindow.map { $0.upperBound - $0.lowerBound } ?? segmentWidth
                            let extended = segment.target == .overlayVideo && labelWidth > 152
                            TimelineZoomMark(profile: profile, label: extended ? value + " · " + originTitle : value,
                                             extended: extended, width: labelWidth,
                                             leading: key.labelWindow?.lowerBound ?? 0, emphasis: emphasis)
                        }
                    }
                    .frame(width: segmentWidth, height: zoomBarHeight, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .editorTimelineHueClip(hue, emphasis: emphasis, width: segmentWidth)
                    .frame(width: segmentWidth, height: zoomBarHeight)
                    .projectingSplit(placement)
                    .transition(.identity)
                    .contentShape(Rectangle())
                    .contextMenu {
                        EditorDeferredMenuContent { clipClipboardMenu(for: .zoom(segment.id)) }
                        Divider()
                        Button(role: .destructive) {
                            removeTimelineTarget(.zoom(segment.id))
                        } label: {
                            EditorSymbolLabel("删除缩放动画", systemImage: "trash")
                        }
                    }
                    .onHover { hovering in
                        hoveredZoomID = hovering ? segment.id : (hoveredZoomID == segment.id ? nil : hoveredZoomID)
                    }
                    .accessibilityElement(children: .ignore)
                    .help("单击选中；拖动移动；拖两端调整保持时间；右键可删除")
                    .accessibilityLabel(String(format: appLocalized("缩放动画 %d"), index + 1))
                    .accessibilityValue(accessibilityValue)
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction {
                        activateTimelineSelection(.zoom(segment.id))
                    }
                    .accessibilityIdentifier(
                        "editor.timeline.zoom.\(segment.id.uuidString)"
                    )
                }.equatable()
                    .editorClipDragFeedback(key.moving && liftedEffectID != segment.id)
                    .opacity(key.moving && liftedEffectID == segment.id ? 0 : 1)
                    .timelineSlotOffset(x: placement.x, reordering: primaryReorderDraft != nil)
                    .zIndex(emphasis == .editing ? 4 : isSelected ? 3 : isHovered ? 1 : 0)
            }

            // 悬浮空白处显示创建起点：拖动形成区间，单击添加 3 秒片段
            // （单击前已有选中项时只清空选择）。
            EditorTimelineCreateIndicator(
                hover: laneHover,
                ownership: gestureOwnership,
                suspended: timelineMediaDragActive || cameraSyncAnchorDrag != nil,
                x: { zoomCreateIndicatorX(location: $0.zoom, width: width, duration: duration) },
                fill: EditorTimelineHue.zoom.solid,
                ink: .white,
                size: 18
            )

            if let dragStart = manualZoomDragStart,
               let dragEnd = manualZoomDragEnd {
                let start = min(dragStart, dragEnd)
                let end = max(dragStart, dragEnd)
                let startX = CGFloat(start / max(duration, 0.001)) * width
                let rangeWidth = max(CGFloat((end - start) / max(duration, 0.001)) * width, 4)
                TimelineRangePreview(hue: .zoom)
                    .frame(width: rangeWidth, height: zoomBarHeight)
                    .offset(x: startX)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: zoomTimelineHeight, alignment: .leading)
        .contentShape(Rectangle())
        // 整条轨道只挂这一个手势：按下时按命中区域（手柄/片段/空白）分发为
        // 调整、移动或创建。此前背景创建手势与片段手势作为兄弟手势相互竞争，
        // 按下永远先落在创建手势上，导致片段选不中、拖不动、手柄失效。
        .gesture(zoomTrackGesture(width: width, duration: duration))
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case let .active(location):
                laneHover.zoom = location
            case .ended:
                laneHover.zoom = nil
            }
        }
    }

    /// 悬浮在空白处且该处有空隙时，返回"+"指示的 x 位置（画布内容坐标）。
    func zoomCreateIndicatorX(location: CGPoint?, width: CGFloat, duration: TimeInterval) -> CGFloat? {
        guard let location,
              manualZoomDragStart == nil else { return nil }
        let zone = EditorTimelineMath.zoomHitZone(
            x: Double(location.x),
            y: Double(location.y),
            segments: timelineZoomSegments,
            width: Double(width),
            duration: duration,
            selectedID: selectedZoomID,
            hoveredID: hoveredZoomID,
            trackHeight: Double(zoomTimelineHeight),
            barHeight: Double(zoomBarHeight),
            segmentsAreOrdered: true
        )
        guard zone == .empty, zoomGrip(at: location, width: width, duration: duration) == nil else { return nil }
        let time = EditorTimelineMath.clampedTime(
            atX: Double(location.x),
            width: Double(width),
            duration: duration
        )
        guard EditorTimelineMath.fitZoomAnimation(
            start: time,
            end: time,
            among: editorStore.project.zoomAnimations,
            duration: duration,
            scale: editorStore.project.motion.defaultZoomScale ?? AppPreferences.rememberedZoomCreationScale,
            transitionDuration: editorStore.project.motion.defaultZoomTransitionDuration
        ) != nil else { return nil }
        return location.x
    }

    enum ZoomTrackDrag: Equatable {
        case create
        case move(UUID)
        case resize(UUID, leading: Bool)
    }

    func isZoomClipEditing(_ id: UUID) -> Bool {
        switch zoomTrackDrag {
        case let .move(activeID), let .resize(activeID, _):
            return activeID == id
        case .create, nil:
            return false
        }
    }

    private func updateZoomPointer(_ value: DragGesture.Value, width: CGFloat, duration: TimeInterval) {
        switch zoomTrackDrag {
        case .create:
            guard gestureOwnership.activeIntent == .zoomCreate else { return }
            manualZoomDragEnd = magneticTime(EditorTimelineMath.clampedTime(
                atX: Double(value.location.x), width: Double(width), duration: duration
            ), width: width, duration: duration)
            if EditorTimelineRangeCreationPolicy.shouldCommit(
                horizontalTranslation: value.translation.width
            ) {
                playbackController.pause()
            }
        case let .move(id):
            guard gestureOwnership.activeIntent == .zoomMove(id),
                  let origin = zoomGestureOrigin else { return }
            let rawDelta = TimeInterval(value.translation.width / max(width, 1)) * duration
            let delta = magneticDelta(rawDelta, start: origin.startTime, end: origin.endTime,
                mode: .move, width: width, duration: duration)
            let moved = EditorTimelineMath.moving(
                animation: origin,
                to: origin.startTime + delta,
                among: editorStore.previewProject.zoomAnimations,
                duration: duration,
                defaultExit: editorStore.project.motion.defaultZoomTransitionDuration
            )
            timelineSnap.validate(edges: [moved.startTime, moved.endTime])
            presentEffectDrag(value, selection: .zoom(id), id: id, mode: .move,
                original: origin.startTime...origin.endTime, result: moved.startTime...moved.endTime,
                width: width, duration: duration, hue: .zoom) {
                previewZoomAnimation(moved)
            }
        case let .resize(id, leading):
            guard gestureOwnership.activeIntent == .zoomResize(id, leading: leading),
                  let origin = zoomGestureOrigin else { return }
            let rawDelta = TimeInterval(value.translation.width / max(width, 1)) * duration
            let delta = magneticDelta(rawDelta, start: origin.startTime, end: origin.endTime,
                mode: leading ? .leading : .trailing, width: width, duration: duration)
            let resized: ZoomAnimationClip
            if leading {
                resized = EditorTimelineMath.resizing(
                    animation: origin,
                    proposedStart: origin.startTime + delta,
                    among: editorStore.previewProject.zoomAnimations,
                    duration: duration,
                    defaultExit: editorStore.project.motion.defaultZoomTransitionDuration
                )
            } else {
                resized = EditorTimelineMath.resizing(
                    animation: origin,
                    proposedEnd: origin.endTime + delta,
                    among: editorStore.previewProject.zoomAnimations,
                    duration: duration,
                    defaultExit: editorStore.project.motion.defaultZoomTransitionDuration
                )
            }
            timelineSnap.validate(edges: [leading ? resized.startTime : resized.endTime])
            presentEffectDrag(value, selection: .zoom(id), id: id, mode: leading ? .leading : .trailing,
                original: origin.startTime...origin.endTime, result: resized.startTime...resized.endTime,
                width: width, duration: duration, hue: .zoom) {
                previewZoomAnimation(resized)
            }
        case nil:
            break
        }
    }

    func zoomTrackGesture(width: CGFloat, duration: TimeInterval) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if zoomTrackDrag == nil {
                    beginZoomTrackDrag(at: value.startLocation, width: width, duration: duration)
                }
                updateZoomPointer(value, width: width, duration: duration)
            }
            .onEnded { value in
                updateZoomPointer(value, width: width, duration: duration)
                endEffectDrag(value)
                let drag = zoomTrackDrag
                let origin = zoomGestureOrigin
                let createStart = manualZoomDragStart
                let createEnd = manualZoomDragEnd
                zoomTrackDrag = nil
                zoomGestureOrigin = nil
                manualZoomDragStart = nil
                manualZoomDragEnd = nil
                defer { effectPressSelection = nil; effectGripClickTarget = nil }
                switch drag {
                case .create:
                    guard gestureOwnership.activeIntent == .zoomCreate else { return }
                    let isDrawnRange = EditorTimelineRangeCreationPolicy.shouldCommit(
                        horizontalTranslation: value.translation.width)
                    if !isDrawnRange && emptyClickClearsSelection {
                        endTimelineGesture(.zoomCreate)
                        return
                    }
                    let start = createStart ?? EditorTimelineMath.clampedTime(
                        atX: Double(value.startLocation.x),
                        width: Double(width),
                        duration: duration
                    )
                    playbackController.pause()
                    createZoomRange(start: start,
                        end: isDrawnRange ? (createEnd ?? start) : start + 3,
                        duration: duration)
                    endTimelineGesture(.zoomCreate)
                case let .move(id):
                    let intent = EditorTimelineGestureIntent.zoomMove(id)
                    guard gestureOwnership.activeIntent == intent else { return }
                    if let origin,
                       timelinePressModifiers.contains(.option),
                       abs(value.translation.width) < 5 {
                        editorStore.cancelInteraction()
                        let clipWidth = max(
                            CGFloat((origin.endTime - origin.startTime) / max(duration, 0.001)) * width,
                            1
                        )
                        let startX = CGFloat(origin.startTime / max(duration, 0.001)) * width
                        let fraction = min(max((value.location.x - startX) / clipWidth, 0), 1)
                        let splitTime = origin.startTime
                            + TimeInterval(fraction) * (origin.endTime - origin.startTime)
                        splitZoomAnimation(id: origin.id, at: splitTime)
                    } else if abs(value.translation.width) < 3 {
                        editorStore.cancelInteraction()
                        finishEffectClick(effectGripClickTarget ?? .zoom(id))
                    } else {
                        commitZoomInteraction()
                    }
                    endTimelineGesture(intent)
                case let .resize(id, leading):
                    let intent = EditorTimelineGestureIntent.zoomResize(id, leading: leading)
                    guard gestureOwnership.activeIntent == intent else { return }
                    if abs(value.translation.width) < 3 {
                        editorStore.cancelInteraction()
                        finishEffectClick(effectGripClickTarget ?? .zoom(id))
                    } else {
                        commitZoomInteraction()
                    }
                    endTimelineGesture(intent)
                case nil:
                    break
                }
            }
    }

    /// 按下手只发生一次：根据起点命中区域决定这次拖动是创建、移动还是调整。
    /// 任何上一次按下遗留的状态都在这里被判定为过期（新的按下证明旧的按下
    /// 已经结束，即使它的 onEnded 因手势取消而丢失）。
    func beginZoomTrackDrag(at point: CGPoint, width: CGFloat, duration: TimeInterval) {
        // EDT-020: the semantic owner is only one part of a drag session.
        // A removed SwiftUI clip can also leave its Store preview transaction
        // and another lane's local draft alive.  Starting from that partial
        // state makes the new clip look selected while updateInteraction is
        // still targeting the previous edit.  A new physical press is a safe
        // boundary, so retire the complete previous session before hit testing.
        cancelActiveTimelineGesture()
        captureEffectPressSelection()
        let zone = EditorTimelineMath.zoomHitZone(
            x: Double(point.x),
            y: Double(point.y),
            segments: timelineZoomSegments,
            width: Double(width),
            duration: duration,
            selectedID: selectedZoomID,
            hoveredID: hoveredZoomID,
            trackHeight: Double(zoomTimelineHeight),
            barHeight: Double(zoomBarHeight),
            segmentsAreOrdered: true
        )
        let target = effectDragTarget(hit: zone, grip: zoomGrip(at: point, width: width, duration: duration),
                                      selection: EditorSelection.zoom)
        switch target {
        case .empty:
            prepareEmptyTimelineClick()
            guard beginTimelineGesture(.zoomCreate) else { return }
            let start = EditorTimelineMath.clampedTime(
                atX: Double(point.x),
                width: Double(width),
                duration: duration
            )
            manualZoomDragStart = magneticTime(start, width: width, duration: duration)
            manualZoomDragEnd = manualZoomDragStart
            zoomTrackDrag = .create
        case let .move(id):
            let intent = EditorTimelineGestureIntent.zoomMove(id)
            guard beginTimelineGesture(intent) else { return }
            guard let segment = timelineZoomSegments.first(where: { $0.id == id }),
                  let clip = zoomAnimation(id: id) else {
                endTimelineGesture(intent)
                return
            }
            playbackController.pause(revealingPlayhead: false)
            beginSelectingZoom(segment)
            zoomGestureOrigin = clip
            editorStore.beginInteraction(tool: .editZoom, selection: .zoom(id))
            timelineInteractionID = editorStore.interaction?.id
            zoomTrackDrag = .move(id)
        case let .resize(id, leading):
            let intent = EditorTimelineGestureIntent.zoomResize(id, leading: leading)
            guard beginTimelineGesture(intent) else { return }
            guard let segment = timelineZoomSegments.first(where: { $0.id == id }),
                  let clip = zoomAnimation(id: id) else {
                endTimelineGesture(intent)
                return
            }
            playbackController.pause(revealingPlayhead: false)
            beginSelectingZoom(segment)
            zoomGestureOrigin = clip
            editorStore.beginInteraction(tool: .editZoom, selection: .zoom(id))
            timelineInteractionID = editorStore.interaction?.id
            zoomTrackDrag = .resize(id, leading: leading)
        }
    }

    var timelineZoomSegments: [TimelineZoomSegment] {
        derivedPresentationCache.zoomSegments(
            animations: displayedEffectTimeline.zoomClips,
            duration: timelineDuration
        )
    }

    func zoomAnimation(id: UUID) -> ZoomAnimationClip? {
        editorStore.project.zoomAnimations.first(where: { $0.id == id })
    }

    func previewZoomAnimation(_ proposed: ZoomAnimationClip) {
        var animation = proposed
        let original = editorStore.project
        if animation.target == .recording,
           let clip = original.zoomAnimations.first(where: { $0.id == animation.id }) {
            animation.lensOverride = original.carriedLens(from: clip.startTime, to: animation.startTime,
                override: clip.lensOverride, texture: clip.textureOverride)
        }
        guard editorStore.previewProject.timeline.zoomClips.first(where: { $0.id == animation.id }) != animation else { return }
        editorStore.updateTimelineInteraction(updatesTimeline: liftedEffectID == nil) { project in
            project.zoomAnimations = original.zoomAnimations
            guard let index = project.zoomAnimations.firstIndex(where: { $0.id == animation.id }) else {
                return
            }
            project.zoomAnimations[index] = animation
            // 相接关系被这次拖动改变时，同步修复结尾片段的退出时长：
            // 不再相接（成为结尾）且没有退出时长的片段补上默认过渡。
            for patch in EditorTimelineMath.exitNormalizations(
                afterEditing: animation.id,
                among: project.zoomAnimations,
                defaultExit: project.motion.defaultZoomTransitionDuration
            ) {
                guard let patchIndex = project.zoomAnimations.firstIndex(where: {
                    $0.id == patch.id
                }) else { continue }
                project.zoomAnimations[patchIndex] = patch
            }
            EditorTimelineAuthoredOrder.normalize(&project.timeline.zoomClips)
        }
    }

    func commitZoomInteraction() {
        do {
            _ = try editorStore.commitInteraction(actionName: "调整缩放")
        } catch {
            editorStore.cancelInteraction()
            onError(error.localizedDescription)
        }
    }

    func beginSelectingZoom(_ segment: TimelineZoomSegment) {
        primaryTrimDraft = nil
        primaryRetimeDraft = nil
        selectedZoomID = segment.id
    }

    func removeZoomAnimation(id: UUID) {
        guard zoomAnimation(id: id) != nil else { return }
        editorStore.cancelInteraction()
        do {
            try editorStore.removeZoom(id: id, actionName: "删除缩放动画")
        } catch {
            onError(error.localizedDescription)
            return
        }
        if selectedZoomID == id {
            selectedZoomID = nil
        }
        if hoveredZoomID == id {
            hoveredZoomID = nil
        }
    }

    func installDeleteKeyMonitor() {
        guard deleteKeyMonitor == nil else { return }
        deleteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { event in
            guard event.window?.identifier == recorderEditorWindowIdentifier, NSApp.modalWindow == nil,
                  pendingAttributePaste == nil else { return event }

            // The crop monitor owns navigation until it commits or cancels.
            // This AppKit monitor outlives SwiftUI's disabled timeline.
            guard !editorStore.cropPresentation.isActive, !editorStore.monitorMode.focused else { return event }

            settleTimelineForInput()
            if event.type == .keyDown, event.targetsPresentedContent || FirstUseTourController.ownsNavigation(event) {
                return event
            }

            if event.type == .leftMouseDown {
                if isTimelinePress(event) {
                    // Clicking inside an inline name editor moves its caret.
                    if let field = TimelineMarkerNameField.editing(in: event.window),
                       field.bounds.contains(field.convert(event.locationInWindow, from: nil)) { return event }
                    // Clicking a clip ends text/bin editing before shortcuts run.
                    if event.modifierFlags.contains(.control) {
                        clipboardContextTime = clipboardTime(at: event.locationInWindow, in: event.window)
                    }
                    pressHadMediaSelection = !editorStore.mediaSelection.ids.isEmpty
                    // Selecting the same motion again does not change its ID.
                    // A timeline press still gives control back to the clip.
                    if MotionElementEditor.shared.selectedTarget(in: editorStore) != nil {
                        MotionElementEditor.shared.selected = []
                    }
                    event.window?.makeFirstResponder(nil)
                    editorStore.claimTimelineKeyboardFocus()
                    // Any click on the timeline means the viewer is back to
                    // the programme, not to the asset they were inspecting.
                    EditorAssetMonitor.shared.returnToProgramme()
                }
                return event
            }

            if event.type == .rightMouseDown {
                clipboardContextTime = clipboardTime(at: event.locationInWindow, in: event.window)
                    ?? playbackController.outputTime
                return event
            }

            let clipboardModifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if let textView = event.window?.firstResponder as? NSTextView, textView.isEditable {
                // Esc normally belongs to the field editor's completion UI.
                // Leave marked text to the input method before cancelling a rename.
                if event.keyCode == 53, clipboardModifiers.isEmpty, !textView.hasMarkedText(),
                   let field = TimelineMarkerNameField.editing(in: event.window) {
                    field.finish(save: false)
                    return nil
                }
                return event
            }
            // Selectable SwiftUI text can own the selection while a timeline clip remains selected.
            if clipboardModifiers == [.command] || clipboardModifiers == [.control],
               event.charactersIgnoringModifiers?.lowercased() == "c",
               let view = event.window?.firstResponder as? NSView,
               view.responds(to: #selector(NSText.copy(_:))),
               view.accessibilitySelectedTextRange().length > 0,
               NSApp.sendAction(#selector(NSText.copy(_:)), to: view, from: nil) {
                return nil
            }
            guard !editorStore.mediaLibraryHasKeyboardFocus else { return event }

            guard event.window?.firstResponder is NSTextField == false,
                  event.window?.firstResponder is EditorShortcutCaptureView == false else { return event }
            if event.window?.firstResponder is EditorSliderKeyboardView, (123...126).contains(event.keyCode) {
                return event
            }
            if MotionElementEditor.shared.ownsAdjustmentKey(event, in: editorStore) { return event }
            if event.keyCode == 53, timelineTool != .select, clipboardModifiers.isEmpty {
                setTimelineTool(.select)
                return nil
            }
            guard let action = editorStore.shortcuts.action(for: event) else { return event }
            if let step = action.frameStep {
                stepTimeline(byFrames: step)
                return nil
            }
            if action == .previousCut || action == .nextCut {
                guard let map = timelineMap else { return event }
                let time = EditorCutNavigation.target(map, from: playbackController.latestOutputTime, forward: action == .nextCut)
                playbackController.endHoverPreview()
                playbackController.seek(to: time, pausing: true)
                timelineScrollView?.revealTimelinePlayhead(
                    mediaContentWidth: timelineContentWidth, outputTime: time, duration: map.outputDuration)
                return nil
            }
            guard !event.isARepeat else { return event }
            switch action {
            case .select: setTimelineTool(.select)
            case .blade: setTimelineTool(.cut)
            case .hand: setTimelineTool(timelineTool == .hand ? .select : .hand)
            case .snap: isSnappingEnabled.toggle()
            case .fit:
                guard gestureOwnership.activeIntent == nil else { return event }
                timelineZoomInputCoalescer.cancel()
                zoomTimeline(to: 1, pointerViewportX: nil)
            case .duplicate where canDuplicateTimelineClips: duplicateTimelineClips()
            case .cut where canDuplicateTimelineClips: cutTimelineClips()
            case .copy:
                let targets = timelineCopyTargets()
                guard !targets.isEmpty else { return event }
                copyTimelineClips(targets)
            case .paste where clipClipboard.hasClip: pasteTimelineClip(at: clipboardInsertionTime)
            case .pasteAttributes: pasteTimelineAttributes(nil)
            case .trimBefore: rippleDeleteBeforePlayhead()
            case .trimAfter: rippleDeleteAfterPlayhead()
            case .remove: return removeCurrentTimelineSelection() ? nil : event
            case .marker: toggleRecordingMarker(at: playbackTime)
            case .split: splitCurrentTimelineSelectionAtPlayhead()
            default: return event
            }
            return nil
        }
    }

    /// Resolve the visible selection once for buttons, keyboard commands
    /// and clipboard eligibility. A child never falls back to its parent.
    private enum CommandTarget {
        case marker(UUID)
        case cameraSync(UUID)
        case motionElements
        case keyboard(KeyboardHintClip)
        case group
        case clip(EditorTimelineDeleteTarget)
    }

    private var commandTarget: CommandTarget? {
        if editorStore.timelineMarkerSelection != nil {
            return selectedRecordingMarker.map { .marker($0.marker.id) }
        }
        if let selectedCameraSyncAnchorID { return .cameraSync(selectedCameraSyncAnchorID) }
        if MotionElementEditor.shared.selectedTarget(in: editorStore) != nil { return .motionElements }
        if case .keyboard = editorStore.selection { return selectedKeyboardClip.map(CommandTarget.keyboard) }
        if groupSelectionCount > 1 { return .group }
        return EditorTimelineDeleteTarget(selection: editorStore.selection).map(CommandTarget.clip)
    }

    var hasTimelineClipSelection: Bool {
        switch commandTarget {
        case .group, .clip: true
        case nil, .marker, .cameraSync, .motionElements, .keyboard: false
        }
    }

    var canRemoveCurrentTimelineSelection: Bool { commandTarget != nil }

    var currentTimelineDeleteHelp: String {
        String(format: appLocalized("%@（%@ 或 Delete）"), appLocalized(currentTimelineDeleteAccessibilityLabel), editorStore.shortcuts[.remove].label)
    }

    private var selectedRegionIsSpotlight: Bool {
        guard case let .mosaic(id) = editorStore.selection else { return false }
        return editorStore.previewProject.timeline.mosaicClips.first(where: { $0.id == id })?.style == .spotlight
    }

    var currentTimelineDeleteAccessibilityLabel: String {
        let clip: EditorTimelineDeleteTarget
        switch commandTarget {
        case nil: return "删除当前时间线选中项"
        case .marker: return "删除录制标记"
        case .cameraSync: return "删除选中的摄像头同步点"
        case .motionElements: return "隐藏动效元素"
        case .keyboard: return "移除此处按键"
        case .group: return "删除所选"
        case let .clip(target): clip = target
        }
        switch clip {
        case .primarySegment: return "删除选中的主片段"
        case .zoom: return "删除选中的缩放动画"
        case .screenMotion: return "删除选中的屏幕 3D"
        case .cameraMotion: return "删除选中的摄像运动"
        case .screenEffect: return "删除选中的画面效果"
        case .mosaic: return selectedRegionIsSpotlight ? "删除选中的突出" : "删除选中的柔化"
        case .sticker: return "删除选中的贴图"
        case .animation: return "删除选中的动效"
        case .audioClip: return "删除选中的音频"
        case .subtitle: return "删除选中的字幕"
        case .videoClip: return "删除选中的视频"
        }
    }

    @discardableResult
    func removeCurrentTimelineSelection() -> Bool {
        guard let target = commandTarget else { return false }
        guard gestureOwnership.activeIntent == nil, rulerPress == nil,
              cameraSyncAnchorDrag == nil, !marqueeModel.isActive else { return true }
        switch target {
        case let .marker(id):
            removeRecordingMarker(id)
        case let .cameraSync(id):
            Task { @MainActor in
                guard selectedCameraSyncAnchorID == id else { return }
                removeCameraSyncAnchor(id: id)
            }
        case .motionElements:
            MotionElementEditor.shared.hideSelected(in: editorStore)
        case let .keyboard(clip):
            applyKeyboardAction(.remove, to: clip)
        case .group:
            let items = multiSelection, primary = selectedPrimarySegmentIDs
            Task { @MainActor in
                guard items == multiSelection, primary == selectedPrimarySegmentIDs else { return }
                removeGroupSelection()
            }
        case let .clip(clip):
            Task { @MainActor in removeTimelineTarget(clip) }
        }
        return true
    }

    /// Current playhead time for split (S) and ripple trim (Q/W).
    var effectiveTimelineEditTime: TimeInterval {
        snappedTimelineTime(playbackTime)
    }

    /// Split the selected authored effect when one is selected. Otherwise `S`
    /// retains its established behaviour on the primary recording lane.
    var canSplitCurrentTimelineSelectionAtPlayhead: Bool {
        if case .keyboard = editorStore.selection { return selectedKeyboardClip?.canSplit(at: effectiveTimelineEditTime) == true }
        let time = effectiveTimelineEditTime
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case let .zoom(id):
            guard let animation = editorStore.project.zoomAnimations.first(where: {
                $0.id == id
            }) else { return false }
            return EditorTimelineMath.split(animation: animation, at: time) != nil
        case let .screenMotion(id):
            guard let clip = editorStore.project.timeline.screenMotionClips.first(where: {
                $0.id == id
            }) else { return false }
            return Self.splitMotionTiming(of: clip.timing, at: time) != nil
        case let .cameraMotion(id):
            guard let clip = editorStore.project.timeline.cameraMotionClips.first(where: {
                $0.id == id
            }) else { return false }
            return Self.splitMotionTiming(of: clip.timing, at: time) != nil
        case let .screenEffect(id):
            return editorStore.project.timeline.screenEffectClips.first { $0.id == id }?.timing.canSplitOverlay(at: time) == true
        case let .mosaic(id):
            guard let clip = editorStore.project.timeline.mosaicClips.first(
                where: { $0.id == id }
            ) else { return false }
            return clip.timing.canSplitOverlay(at: time)
        case let .sticker(id):
            guard let clip = editorStore.project.timeline.stickerClips.first(
                where: { $0.id == id }
            ) else { return false }
            return clip.timing.canSplitOverlay(at: time)
        case let .animation(id):
            return editorStore.project.timeline.animationClips.first { $0.id == id }
                .map { $0.timing.canSplitOverlay(at: time) } ?? false
        case let .audioClip(id):
            return editorStore.project.timeline.audioClips.first { $0.id == id }
                .map { $0.timing.canSplitOverlay(at: time) } ?? false
        case let .subtitle(id):
            return editorStore.project.timeline.subtitleCues.first { $0.id == id }
                .map { $0.timing.canSplitOverlay(at: time) } ?? false
        case let .videoClip(id):
            return editorStore.project.timeline.videoClips.first { $0.id == id }
                .map { $0.timing.canSplitOverlay(at: time) } ?? false
        case nil:
            return primarySplitCandidate != nil
        }
    }

    var currentTimelineSplitHelp: String {
        if case .keyboard = editorStore.selection { return "在播放头处分割按键提示（%@）" }
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case .zoom:
            return "在播放头处分割选中的缩放动画（%@）"
        case .screenMotion:
            return "在播放头处分割选中的屏幕 3D（%@）"
        case .cameraMotion:
            return "在播放头处分割选中的摄像运动（%@）"
        case .screenEffect:
            return "在播放头处分割选中的画面效果（%@）"
        case .mosaic:
            return selectedRegionIsSpotlight ? "在播放头处分割选中的突出（%@）" : "在播放头处分割选中的柔化（%@）"
        case .sticker:
            return "在播放头处分割选中的贴图（%@）"
        case .animation:
            return "在播放头处分割选中的动效（%@）"
        case .audioClip:
            return "在播放头处分割选中的音频（%@）"
        case .subtitle:
            return "在播放头处分割选中的字幕（%@）"
        case .videoClip:
            return "在播放头处分割选中的视频（%@）"
        case nil:
            return "在播放头处分割主片段（%@）；按住 ⌥ 点击片段可直接切开"
        }
    }

    var currentTimelineSplitAccessibilityLabel: String {
        if case .keyboard = editorStore.selection { return "分割按键提示" }
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case .zoom: return "分割选中的缩放动画"
        case .screenMotion: return "分割选中的屏幕 3D"
        case .cameraMotion: return "分割选中的摄像运动"
        case .screenEffect: return "分割选中的画面效果"
        case .mosaic: return selectedRegionIsSpotlight ? "分割选中的突出" : "分割选中的柔化"
        case .sticker: return "分割选中的贴图"
        case .animation: return "分割选中的动效"
        case .audioClip: return "分割选中的音频"
        case .subtitle: return "分割选中的字幕"
        case .videoClip: return "分割选中的视频"
        case nil: return "在播放头处分割主片段"
        }
    }

    func splitCurrentTimelineSelectionAtPlayhead() {
        if case .keyboard = editorStore.selection {
            editSelectedKeyboardTiming(.split)
            return
        }
        let time = effectiveTimelineEditTime
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case let .zoom(id):
            splitZoomAnimation(id: id, at: time)
        case let .screenMotion(id):
            splitMotionClip(track: .screen, id: id, atTime: time)
        case let .cameraMotion(id):
            splitMotionClip(track: .camera, id: id, atTime: time)
        case let .screenEffect(id):
            splitScreenEffectClip(id: id, atTime: time)
        case let .mosaic(id):
            splitMosaicClip(id: id, atTime: time)
        case let .sticker(id):
            splitStickerClip(id: id, atTime: time)
        case let .animation(id):
            splitPostProductionClip(.animation(id), at: time)
        case let .audioClip(id):
            splitPostProductionClip(.audioClip(id), at: time)
        case let .subtitle(id):
            splitPostProductionClip(.subtitle(id), at: time)
        case let .videoClip(id):
            splitPostProductionClip(.videoClip(id), at: time)
        case nil:
            splitPrimarySegmentAtPlayhead()
        }
    }

    /// Splits an animation, audio or subtitle clip at the playhead. The
    /// right half of an audio clip keeps playing the same part of its file.
    func splitPostProductionClip(_ target: EditorTimelineSplitTarget, at time: TimeInterval) {
        func halves(_ timing: OverlayTiming) -> (OverlayTiming, OverlayTiming)? {
            guard timing.canSplitOverlay(at: time) else { return nil }
            return (OverlayTiming(startTime: timing.startTime, duration: time - timing.startTime),
                    OverlayTiming(startTime: time, duration: timing.endTime - time))
        }
        var timeline = editorStore.project.timeline
        var selected: EditorSelection?
        switch target {
        case let .animation(id):
            guard let i = timeline.animationClips.firstIndex(where: { $0.id == id }),
                  let (left, right) = halves(timeline.animationClips[i].timing) else { return }
            var tail = timeline.animationClips[i]
            tail.id = UUID(); tail.timing = right
            tail.timeOffset += left.duration * tail.playbackRate
            timeline.animationClips[i].timing = left
            timeline.animationClips.append(tail)
            selected = .animation(tail.id)
        case let .audioClip(id):
            guard let i = timeline.audioClips.firstIndex(where: { $0.id == id }),
                  let (left, right) = halves(timeline.audioClips[i].timing) else { return }
            var tail = timeline.audioClips[i]
            tail.id = UUID(); tail.timing = right
            tail.sourceStart += left.duration * tail.playbackRate
            tail.fadeIn = 0
            timeline.audioClips[i].timing = left
            timeline.audioClips[i].fadeOut = 0
            timeline.audioClips.append(tail)
            selected = .audioClip(tail.id)
        case let .subtitle(id):
            guard let i = timeline.subtitleCues.firstIndex(where: { $0.id == id }),
                  let (left, right) = halves(timeline.subtitleCues[i].timing) else { return }
            var tail = timeline.subtitleCues[i]
            tail.id = UUID(); tail.timing = right
            timeline.subtitleCues[i].timing = left
            timeline.subtitleCues.append(tail)
            timeline.subtitleCues.sort { $0.timing.startTime < $1.timing.startTime }
            selected = .subtitle(tail.id)
        case let .videoClip(id):
            guard let i = timeline.videoClips.firstIndex(where: { $0.id == id }),
                  let (left, right) = halves(timeline.videoClips[i].timing) else { return }
            var tail = timeline.videoClips[i]
            tail.id = UUID(); tail.timing = right
            tail.sourceStart += left.duration * tail.playbackRate
            timeline.videoClips[i].timing = left
            timeline.videoClips.append(tail)
            selected = .videoClip(tail.id)
        default:
            return
        }
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: "分割")
            if let selected {
                editorStore.selection = selected
                showSplit(at: time, selection: selected)
            }
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Q/W on an animation, audio or subtitle clip: drop the part before
    /// (keepsEnd) or after the playhead. Audio keeps its place in the file.
    func trimPostProductionClip(_ target: EditorTimelineSplitTarget, keepsEnd: Bool, at time: TimeInterval) {
        func trimmed(_ timing: OverlayTiming) -> OverlayTiming? {
            guard timing.canSplitOverlay(at: time) else { return nil }
            return keepsEnd
                ? OverlayTiming(startTime: time, duration: timing.endTime - time)
                : OverlayTiming(startTime: timing.startTime, duration: time - timing.startTime)
        }
        var timeline = editorStore.project.timeline
        switch target {
        case let .animation(id):
            guard let i = timeline.animationClips.firstIndex(where: { $0.id == id }),
                  let timing = trimmed(timeline.animationClips[i].timing) else { return }
            if keepsEnd { timeline.animationClips[i].timeOffset += (timing.startTime - timeline.animationClips[i].timing.startTime) * timeline.animationClips[i].playbackRate }
            timeline.animationClips[i].timing = timing
        case let .audioClip(id):
            guard let i = timeline.audioClips.firstIndex(where: { $0.id == id }),
                  let timing = trimmed(timeline.audioClips[i].timing) else { return }
            if keepsEnd { timeline.audioClips[i].sourceStart += (timing.startTime - timeline.audioClips[i].timing.startTime) * timeline.audioClips[i].playbackRate }
            timeline.audioClips[i].timing = timing
        case let .subtitle(id):
            guard let i = timeline.subtitleCues.firstIndex(where: { $0.id == id }),
                  let timing = trimmed(timeline.subtitleCues[i].timing) else { return }
            timeline.subtitleCues[i].timing = timing
        case let .videoClip(id):
            guard let i = timeline.videoClips.firstIndex(where: { $0.id == id }),
                  let timing = trimmed(timeline.videoClips[i].timing) else { return }
            if keepsEnd { timeline.videoClips[i].sourceStart += (timing.startTime - timeline.videoClips[i].timing.startTime) * timeline.videoClips[i].playbackRate }
            timeline.videoClips[i].timing = timing
        default:
            return
        }
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: keepsEnd ? "删除播放头之前" : "删除播放头之后")
        } catch {
            onError(error.localizedDescription)
        }
    }

    func trimZoomAnimation(
        id: UUID,
        edge: RecordingSegmentTrimEdge,
        at time: TimeInterval
    ) {
        guard let clip = editorStore.project.zoomAnimations.first(where: { $0.id == id }) else { return }
        guard time > clip.startTime + 0.01, time < clip.endTime - 0.01 else { return }
        let duration = timelineDuration
        let resized: ZoomAnimationClip
        switch edge {
        case .left:
            resized = EditorTimelineMath.resizing(
                animation: clip,
                proposedStart: time,
                among: editorStore.project.zoomAnimations,
                duration: duration,
                defaultExit: editorStore.project.motion.defaultZoomTransitionDuration
            )
            guard resized.startTime != clip.startTime else { return }
        case .right:
            resized = EditorTimelineMath.resizing(
                animation: clip,
                proposedEnd: time,
                among: editorStore.project.zoomAnimations,
                duration: duration,
                defaultExit: editorStore.project.motion.defaultZoomTransitionDuration
            )
            guard resized.endTime != clip.endTime else { return }
        }
        do {
            try editorStore.replaceZoom(
                resized,
                actionName: edge == .left ? "修剪缩放开头" : "修剪缩放结尾"
            )
            seekTimeline(to: edge == .left ? resized.startTime : resized.endTime)
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// Q: remove the current segment material before the edit point and ripple
    /// everything after it left. When a timed effect (zoom or motion) is selected,
    /// trim its leading edge to the edit point instead of affecting the primary clip.
    func rippleDeleteBeforePlayhead() {
        if case .keyboard = editorStore.selection {
            editSelectedKeyboardTiming(.trimStart)
            return
        }
        let editTime = effectiveTimelineEditTime
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case let .zoom(id):
            trimZoomAnimation(id: id, edge: .left, at: editTime)
        case let .screenMotion(id):
            trimMotionClip(track: .screen, id: id, edge: .left, at: editTime)
        case let .cameraMotion(id):
            trimMotionClip(track: .camera, id: id, edge: .left, at: editTime)
        case let .screenEffect(id):
            trimScreenEffectClip(id: id, edge: .left, atTime: editTime)
        case let .mosaic(id):
            trimMosaicClip(id: id, edge: .left, atTime: editTime)
        case let .sticker(id):
            trimStickerClip(id: id, edge: .left, atTime: editTime)
        case let .animation(id):
            trimPostProductionClip(.animation(id), keepsEnd: true, at: editTime)
        case let .audioClip(id):
            trimPostProductionClip(.audioClip(id), keepsEnd: true, at: editTime)
        case let .subtitle(id):
            trimPostProductionClip(.subtitle(id), keepsEnd: true, at: editTime)
        case let .videoClip(id):
            trimPostProductionClip(.videoClip(id), keepsEnd: true, at: editTime)
        case nil:
            rippleTrimPrimarySegment(.left)
        }
    }

    /// W: remove material from the edit point to the current segment's next edit
    /// and ripple the following segment to the same frame boundary. When a timed
    /// effect is selected, trim its trailing edge to the edit point instead.
    func rippleDeleteAfterPlayhead() {
        if case .keyboard = editorStore.selection {
            editSelectedKeyboardTiming(.trimEnd)
            return
        }
        let editTime = effectiveTimelineEditTime
        switch EditorTimelineSplitTarget(selection: editorStore.selection) {
        case let .zoom(id):
            trimZoomAnimation(id: id, edge: .right, at: editTime)
        case let .screenMotion(id):
            trimMotionClip(track: .screen, id: id, edge: .right, at: editTime)
        case let .cameraMotion(id):
            trimMotionClip(track: .camera, id: id, edge: .right, at: editTime)
        case let .screenEffect(id):
            trimScreenEffectClip(id: id, edge: .right, atTime: editTime)
        case let .mosaic(id):
            trimMosaicClip(id: id, edge: .right, atTime: editTime)
        case let .sticker(id):
            trimStickerClip(id: id, edge: .right, atTime: editTime)
        case let .animation(id):
            trimPostProductionClip(.animation(id), keepsEnd: false, at: editTime)
        case let .audioClip(id):
            trimPostProductionClip(.audioClip(id), keepsEnd: false, at: editTime)
        case let .subtitle(id):
            trimPostProductionClip(.subtitle(id), keepsEnd: false, at: editTime)
        case let .videoClip(id):
            trimPostProductionClip(.videoClip(id), keepsEnd: false, at: editTime)
        case nil:
            rippleTrimPrimarySegment(.right)
        }
    }

    func removeTimelineTarget(_ target: EditorTimelineDeleteTarget) {
        let revision = editorStore.timelineRevision
        showRemoval(target)
        defer { if revision == editorStore.timelineRevision { interactionMotion.surface?.cancel() } }
        withTransaction(Transaction(animation: nil)) {
            switch target {
            case let .primarySegment(id):
                removePrimarySegment(id: id)
            case let .screenMotion(id):
                guard let clip = persistedMotionClip(track: .screen, id: id) else { return }
                removeMotionClip(clip)
            case let .cameraMotion(id):
                guard let clip = persistedMotionClip(track: .camera, id: id) else { return }
                removeMotionClip(clip)
            case let .zoom(id):
                removeZoomAnimation(id: id)
            case .screenEffect, .mosaic, .sticker, .animation, .audioClip, .subtitle, .videoClip:
                do {
                    try editorStore.removeOverlay(target)
                } catch {
                    onError(error.localizedDescription)
                }
            }
        }
    }

    func removeDeleteKeyMonitor() {
        guard let deleteKeyMonitor else { return }
        NSEvent.removeMonitor(deleteKeyMonitor)
        self.deleteKeyMonitor = nil
    }

    /// The native viewport routes wheel and pinch to the current layout.
    /// Both use the same scale scene as the slider and overview grips.
    func handleTimelineZoomEvent(_ event: NSEvent, in scroll: NSScrollView) -> NSEvent? {
        guard !editorStore.monitorMode.focused, scroll === timelineScrollView else { return event }
        let point = scroll.convert(event.locationInWindow, from: nil)
        guard scroll.visibleRect.contains(point) else { return event }
        playbackController.noteEditorInput()
        let delta: CGFloat
        switch event.type {
        case .scrollWheel:
            // Preserve ordinary vertical scrolling in tall multi-track projects.
            if timelineCanvasHeight > timelineViewportHeight,
               !event.modifierFlags.contains(.command) { return event }
            delta = event.deltaY
            guard delta.isFinite, abs(delta) > 0.01,
                  EditorTimelineScrollWheelPolicy.intent(deltaX: event.deltaX, deltaY: delta) == .zoom
            else { return event }
        case .magnify:
            guard event.magnification.isFinite, abs(event.magnification) > 0.001 else { return event }
            delta = event.magnification * 5
        default:
            return event
        }
        let viewportX = point.x - scroll.bounds.minX
        setTimelineHoverLocation(CGPoint(x: viewportX, y: hoveredTimelineViewportY ?? 0))
        enqueueTimelineZoomWithWheel(deltaY: delta, at: viewportX)
        return nil
    }

    /// 悬浮定位与预览轴驱动。AppKit 的 mouse-moved 只投递给指针下最上层
    /// 的 tracking area：片段、缩切段、运镜段各自带悬浮高亮的 `.onHover`
    /// 之后，ScrollView 容器上的 `onContinuousHover` 在元素上方完全收不到
    /// 移动事件，预览轴因此只在标尺等空白区域跟手。改为窗口级监视器按滚
    /// 动视图坐标系换算，任何子视图都不再吞掉悬浮位置；事件照常透传。
    func installHoverTrackingMonitor() {
        guard hoverTrackingMonitor == nil else { return }
        hoverPreviewGate.isEnabled = isHoverPreviewEnabled
        let previewGate = hoverPreviewGate
        hoverTrackingMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved]
        ) { event in
            updateTimelineHoverLocation(
                with: event,
                isPreviewEnabled: previewGate.isEnabled
            )
            return event
        }
    }

    func removeHoverTrackingMonitor() {
        guard let hoverTrackingMonitor else { return }
        NSEvent.removeMonitor(hoverTrackingMonitor)
        self.hoverTrackingMonitor = nil
    }

    func updateTimelineHoverLocation(
        with event: NSEvent,
        isPreviewEnabled: Bool
    ) {
        // Hand mode clears the hover state once on entry. Avoid issuing
        // preview cancellations on every subsequent mouse move.
        guard timelineTool != .hand, !editorStore.monitorMode.focused else { return }
        guard !editorStore.cropPresentation.isActive else {
            clearTimelineHoverLocation()
            return
        }
        guard event.window?.identifier?.rawValue
                  == "cn.laogou.dogsc.editor-window",
              let scrollView = timelineScrollView,
              event.window === scrollView.window else { return }
        playbackController.noteEditorInput()
        let point = scrollView.convert(event.locationInWindow, from: nil)
        let bounds = scrollView.bounds
        guard scrollView.visibleRect.contains(point), point.x >= bounds.minX, point.x <= bounds.maxX,
              point.y >= bounds.minY, point.y <= bounds.maxY else {
            clearTimelineHoverLocation()
            return
        }
        // 与 SwiftUI `.local` 坐标系对齐：原点左上、y 向下。
        let viewportX = point.x - bounds.origin.x
        let viewportY = scrollView.isFlipped
            ? point.y - bounds.origin.y
            : bounds.maxY - point.y
        setTimelineHoverLocation(CGPoint(x: viewportX, y: viewportY))
        // 播放中画布由播放时钟独占，悬浮只移动参考线；暂停且开启预览时才让画布
        // 实时预览所指帧（EDT-030）。
        guard isPreviewEnabled else {
            playbackController.endHoverPreview()
            return
        }
        guard !playbackController.isPlaying else { return }
        let contentX = viewportX + scrollView.timelineVisibleMediaRect.origin.x
        let time = EditorTimelineMath.clampedTime(
            atX: Double(contentX),
            width: Double(max(timelineContentWidth, 1)),
            duration: timelineDuration
        )
        playbackController.updateHoverPreview(to: time)
    }

    func clearTimelineHoverLocation() {
        setTimelineHoverLocation(nil)
        playbackController.endHoverPreview()
    }

    func setTimelineHoverLocation(_ point: CGPoint?) {
        timelineHoverLocation.update(to: point)
        // A sheet or another window may consume the Option key-up event.
        // Reconcile with the live flags instead of retaining a stale blade.
        isOptionHeld = point != nil && NSEvent.modifierFlags.contains(.option) && timelineTool == .select
        let cutPoint = isOptionHeld ? point : nil
        if hoveredTimelineCutPoint != cutPoint { hoveredTimelineCutPoint = cutPoint }
        updatePrimarySeamHover(at: point)
    }

    func installModifierFlagsMonitor() {
        guard modifierFlagsMonitor == nil else { return }
        modifierFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            isOptionHeld = event.window?.identifier?.rawValue == "cn.laogou.dogsc.editor-window"
                && !event.targetsPresentedContent && timelineTool == .select
                && event.modifierFlags.contains(.option)
            hoveredTimelineCutPoint = isOptionHeld ? timelineHoverLocation.viewportPoint : nil
            return event
        }
    }

    func removeModifierFlagsMonitor() {
        guard let modifierFlagsMonitor else { return }
        NSEvent.removeMonitor(modifierFlagsMonitor)
        self.modifierFlagsMonitor = nil
        isOptionHeld = false
        hoveredTimelineCutPoint = nil
    }

    private func isTimelinePress(_ event: NSEvent) -> Bool {
        guard let scroll = timelineScrollView, let window = scroll.window, event.window === window else { return false }
        let point = scroll.convert(event.locationInWindow, from: nil)
        return scroll.bounds.intersection(scroll.visibleRect).contains(point)
    }

    /// EDT-016/020: SwiftUI may omit `onEnded` when a view disappears during a
    /// ripple edit or loses its window. Tie every timeline gesture to AppKit's
    /// real mouse lifecycle so a stale move/resize cannot own the next click.
    func installPrimarySegmentDragCompletionMonitors() {
        guard dragMonitors.local == nil else { return }
        removePrimarySegmentDragGlobalCompletionMonitor()

        dragMonitors.local = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp, .keyDown]
        ) { event in
            switch event.type {
            case .leftMouseUp:
                scheduleTimelineReleaseCleanup()
            case .leftMouseDown:
                dragMonitors.pressID &+= 1
                dragMonitors.modifiers = nil
                // A new physical press proves any still-active semantic drag
                // belongs to an older session. Clear it before SwiftUI routes
                // this same event to the newly pressed clip.
                recoverAbandonedTimelineGesture()
                // Only a press in the tracks can start a timeline gesture.
                // Preserve outside-window release recovery for that press.
                if isTimelinePress(event) {
                    dragMonitors.modifiers = event.modifierFlags
                    interactionMotion.surface?.cancel()
                    installPrimarySegmentDragGlobalCompletionMonitorIfNeeded()
                    return primaryRetimeMouseDown(event)
                } else {
                    removePrimarySegmentDragGlobalCompletionMonitor()
                }
            case .rightMouseDown:
                recoverAbandonedTimelineGesture()
                removePrimarySegmentDragGlobalCompletionMonitor()
            case .keyDown where event.keyCode == 53: // Escape
                interactionMotion.surface?.cancel()
                recoverAbandonedTimelineGesture()
                removePrimarySegmentDragGlobalCompletionMonitor()
            default:
                break
            }
            return event
        }
    }

    func installPrimarySegmentDragGlobalCompletionMonitorIfNeeded() {
        guard dragMonitors.global == nil else { return }
        dragMonitors.global = NSEvent.addGlobalMonitorForEvents(
            matching: .leftMouseUp
        ) { _ in
            scheduleTimelineReleaseCleanup()
        }
    }

    private func scheduleTimelineReleaseCleanup() {
        // Let the control handle mouseUp first. Under load a second press
        // can arrive before this block runs, and owns its own drag and monitor.
        let pressID = dragMonitors.pressID
        DispatchQueue.main.async {
            guard dragMonitors.pressID == pressID else { return }
            recoverAbandonedTimelineGesture()
            removePrimarySegmentDragGlobalCompletionMonitor()
        }
    }

    func removePrimarySegmentDragGlobalCompletionMonitor() {
        dragMonitors.modifiers = nil
        guard let monitor = dragMonitors.global else { return }
        NSEvent.removeMonitor(monitor)
        dragMonitors.global = nil
    }

    func removePrimarySegmentDragCompletionMonitors() {
        if let monitor = dragMonitors.local {
            NSEvent.removeMonitor(monitor)
            dragMonitors.local = nil
        }
        removePrimarySegmentDragGlobalCompletionMonitor()
    }

    func endPrimarySegmentDrag() {
        interactionMotion.pickup = nil
        interactionMotion.cancelRemap()
        primaryPickedUp = false
        primaryVisualTransferTarget = nil
        primaryVisualTransferOffsetY = 0
        timelineSnap.reset()
        draggedPrimarySegmentID = nil
        primarySegmentDragTranslation = 0
        primaryReorderDraft = nil
        primaryReorderPreviewTimeline = nil
    }

    var hasTransientTimelineGesture: Bool {
        primaryPointerSession != nil
            || rulerPress != nil
            || gestureOwnership.activeIntent != nil
            || draggedPrimarySegmentID != nil
            || primaryTrimDraft != nil
            || primaryRetimeDraft != nil
            || overlayPointerPress != nil
            || overlayTimelineDrag != nil
            || overlayCreateStart != nil
            || overlayCreateRange != nil
            || zoomTrackDrag != nil
            || zoomGestureOrigin != nil
            || manualZoomDragStart != nil
            || manualZoomDragEnd != nil
            || motionTrackDrag != nil
            || motionGestureOrigin != nil
            || motionCreateDrag != nil
    }

    func recoverAbandonedTimelineGesture() {
        guard hasTransientTimelineGesture else { return }
        cancelActiveTimelineGesture()
    }

    func enqueueTimelineZoomWithWheel(deltaY: CGFloat, at pointer: CGFloat) {
        guard timelineDuration > 0 else { return }
        let lastInput = ContinuousClock.now
        timelineZoomInputCoalescer.enqueue(
            currentZoom: timelineZoom,
            deltaY: deltaY,
            pointerViewportX: pointer
        ) { targetZoom, pointerViewportX in
            zoomTimeline(to: targetZoom, pointerViewportX: pointerViewportX, lastInput: lastInput)
        }
    }

    func enqueueTimelineZoom(scaleBy factor: Double) {
        let lastInput = ContinuousClock.now
        timelineZoomInputCoalescer.enqueue(
            currentZoom: timelineZoom, scaleBy: factor, pointerViewportX: nil
        ) { targetZoom, pointerViewportX in
            zoomTimeline(to: targetZoom, pointerViewportX: pointerViewportX, lastInput: lastInput)
        }
    }

    /// TLZ-001/PRE-005: update scale and offset simultaneously. A frame at
    /// the new width with the old origin moves the frame beneath the pointer.
    func zoomTimeline(to requestedZoom: Double, pointerViewportX: CGFloat?, leadingFraction: CGFloat? = nil,
                      lastInput: ContinuousClock.Instant = .now) {
        let newZoom = EditorTimelineZoomPolicy.clamped(requestedZoom)
        guard newZoom != timelineZoom else { return }
        guard let scrollView = timelineScrollView else {
            timelineZoom = newZoom
            settledZoom = newZoom
            return
        }
        let viewportWidth = TimelineAxis.mediaWidth(scrollView.contentView.bounds.width)
        let currentWidth = max((scrollView.documentView as? NativeTimelineDocument)?.mediaWidth
                               ?? timelineContentWidth, viewportWidth)
        // The same media span drives fit, zoom, ruler, playhead and overview.
        let targetContentWidth = viewportWidth * CGFloat(newZoom)
        let currentOffset = scrollView.timelineDocumentRect.minX
        let resolvedViewportX = pointerViewportX.map { min(max($0 - TimelineAxis.inset, 0), viewportWidth) }
            ?? fallbackTimelineZoomViewportX(
                contentWidth: currentWidth,
                viewportWidth: viewportWidth,
                contentOffset: currentOffset
            )
        let anchor = EditorTimelineZoomAnchor(
            pointerViewportX: resolvedViewportX,
            contentOffsetX: currentOffset,
            contentWidth: currentWidth,
            targetContentWidth: targetContentWidth
        )
        let targetOffset = leadingFraction.map {
            min(max($0 * targetContentWidth, 0), max(targetContentWidth - viewportWidth, 0))
        } ?? anchor.scrollOffset(viewportWidth: viewportWidth)
        let targetVisibleRange = max(0, targetOffset - TimelineAxis.inset)...min(
            targetOffset + viewportWidth + TimelineAxis.inset, targetContentWidth
        )

        // During a continuous gesture the native document remains the source
        // of truth for pointer, playhead and overview geometry. The editing
        // tree only needs a new layout when the gesture comes to rest.
        let document = scrollView.documentView as? NativeTimelineDocument
        let shouldProject = document != nil && canProjectTimeline
        // Commit the overview, slider, content and cursor in a single frame.
        if shouldProject {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
        }
        defer { if shouldProject { CATransaction.commit() } }
        if shouldProject, let document {
            document.startProjection(scene: scaleScene(width: currentWidth), lastInput: lastInput) { width, visible in
                commitTimelineScale(width: width, visible: visible)
            }
        } else {
            document?.endProjection()
        }
        timelineZoom = newZoom
        if !shouldProject { commitTimelineScale(width: targetContentWidth, visible: targetVisibleRange) }

        document?.setViewport(width: targetContentWidth, offset: targetOffset)
    }

    private var canProjectTimeline: Bool {
        !isLayoutTransitioning && !hasTransientTimelineGesture && !timelineMediaDragActive
            && !showsCameraSyncTimeline && !motionGroupFolded
            && timelineDuration > 0 && !primaryDisplaySegments.isEmpty
    }

    func beginTimelinePan(_ document: NativeTimelineDocument) {
        guard canProjectTimeline else { return }
        document.startProjection(scene: scaleScene(width: document.mediaWidth), motion: .pan) { width, visible in
            commitTimelineScale(width: width, visible: visible)
        }
    }

    /// Window zoom shares the continuous scale renderer with the zoom
    /// control. Its lifetime follows AppKit, not a gesture timeout.
    func beginWindowZoom(_ document: NativeTimelineDocument) {
        guard canProjectTimeline else { return }
        document.endProjection()
        document.startProjection(scene: scaleScene(width: document.mediaWidth), motion: .window(CGFloat(timelineZoom))) { width, visible in
            commitTimelineScale(width: width, visible: visible)
        }
    }

    private func commitTimelineScale(width: CGFloat, visible: ClosedRange<CGFloat>) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            settledZoom = timelineZoom
            timelineContentWidth = width
            timelineVisibleDocumentRange = visible
        }
    }

    /// A defaults notification invalidates all of the editor's preference
    /// readers. Checkpoint on departure or deactivation, off the scrub path.
    func persistTimelineZoomImmediately() {
        let project = editorStore.project
        guard timelineZoom != AppPreferences.timelineZoom(for: project) else { return }
        AppPreferences.rememberTimelineZoom(timelineZoom, for: project)
    }

    func fallbackTimelineZoomViewportX(
        contentWidth: CGFloat,
        viewportWidth: CGFloat,
        contentOffset: CGFloat
    ) -> CGFloat {
        guard timelineDuration > 0 else { return viewportWidth / 2 }
        let playheadDocumentX = CGFloat(playbackTime / timelineDuration) * contentWidth
        if playheadDocumentX >= contentOffset,
           playheadDocumentX <= contentOffset + viewportWidth {
            return playheadDocumentX - contentOffset
        }
        return viewportWidth / 2
    }

    func splitZoomAnimation(id: UUID, at time: TimeInterval) {
        guard let index = editorStore.project.zoomAnimations.firstIndex(where: { $0.id == id }),
              let pair = EditorTimelineMath.split(
                animation: editorStore.project.zoomAnimations[index],
                at: time
              ) else { return }
        var timeline = editorStore.project.timeline
        timeline.zoomClips[index] = pair.0
        var right = pair.1
        if right.target == .recording {
            right.lensOverride = editorStore.project.carriedLens(from: pair.0.startTime, to: right.startTime,
                override: pair.0.lensOverride, texture: pair.0.textureOverride)
        }
        timeline.zoomClips.insert(right, at: index + 1)
        do {
            try editorStore.replaceTimeline(with: timeline, actionName: "拆分缩放")
        } catch {
            onError(error.localizedDescription)
            return
        }
        selectedZoomID = pair.1.id
        showSplit(at: time, selection: .zoom(pair.1.id))
        seekTimeline(to: time)
    }

    func createZoomRange(
        start: TimeInterval,
        end: TimeInterval,
        duration: TimeInterval
    ) {
        do {
            if let id = try editorStore.createZoom(in: mediaSession, start: start, end: end, duration: duration) {
                activateTimelineSelection(.zoom(id))
            }
        } catch {
            onError(error.localizedDescription)
        }
    }

    /// A clip's length as people say it: "4.7s", "12s", "1:05".
    func timelineClipLength(_ duration: TimeInterval) -> String {
        TimelineFilmBadge.duration(duration)
    }

    func timelineTimestamp(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((time * 100).rounded(.down)), 0)
        let minutes = centiseconds / 6_000
        let seconds = (centiseconds / 100) % 60
        let fraction = centiseconds % 100
        return String(format: "%d:%02d.%02d", minutes, seconds, fraction)
    }
}

extension EditorStore {
    /// Drawing on the track and inserting from the library share the same
    /// neighbour constraints, pointer seed and single undo operation.
    func createZoom(in mediaSession: EditorMediaSession, start: TimeInterval,
                    end: TimeInterval, duration: TimeInterval, pace: ZoomPaceMode = .hold) throws -> UUID? {
        // 空白处创建：范围拟合进两段之间的空隙（小间隙也能放下、洞口吸到相接），
        // 只有完全没有空隙时才不创建。
        guard var animation = EditorTimelineMath.fitZoomAnimation(
            start: start,
            end: end,
            among: project.zoomAnimations,
            duration: duration,
            scale: project.motion.defaultZoomScale ?? AppPreferences.rememberedZoomCreationScale,
            easing: project.motion.defaultZoomEasing,
            transitionDuration: project.motion.defaultZoomTransitionDuration
        ) else { return nil }
        // CAM-002/CAM-008: a range drawn by hand chooses its timing, not a
        // permanently fixed camera point. Seed the automatic composition from
        // the recorded pointer at the fitted start; the inspector still lets
        // the user opt into manual positioning for this exact clip.
        if animation.origin == .automatic,
           let pointer = mediaSession.mediaPlan?.pointer.evaluation(
               at: animation.startTime,
               motion: project.motion,
               style: project.cursorStyle
           ).position {
            animation.focus = pointer.constrained(
                to: ZoomViewportTransform.focusEdgeInset
            )
        }
        animation.changePace(to: pace)
        try insertZoom(animation, actionName: "添加缩放")
        return animation.id
    }
}
