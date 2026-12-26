import AppKit
import RecorderCore
import SwiftUI

// MARK: - Tools: 选择 (A) / 切割 (B) / 平移 (H)

extension EditorTimelineView {
    /// The tool monitor may consume a shortcut before the edit monitor
    /// sees it. Finish even a queued pan before installing new hit targets.
    func settleTimelineForInput() {
        timelineZoomInputCoalescer.flush()
        timelineViewportUpdate.flush()
        (timelineScrollView?.documentView as? NativeTimelineDocument)?.endProjection(flush: true)
    }

    func setTimelineTool(_ tool: EditorTimelineTool) {
        guard timelineTool != tool else { return }
        settleTimelineForInput()
        if gestureOwnership.activeIntent != nil || editorStore.interaction != nil {
            cancelActiveTimelineGesture()
        }
        timelineTool = tool
        if tool == .hand { clearTimelineHoverLocation() }
        isOptionHeld = false
        hoveredTimelineCutPoint = nil
        // A mouse-down can already be queued behind the shortcut. The
        // outer SwiftUI host owns the tool layer in the scroll document.
        timelineScrollView?.window?.contentView?.layoutSubtreeIfNeeded()
    }

    func installTimelineToolKeyMonitor() {
        guard toolKeyMonitor == nil else { return }
        toolKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window?.identifier?.rawValue == "cn.laogou.dogsc.editor-window",
                  !event.targetsPresentedContent, !event.isARepeat,
                  !editorStore.cropPresentation.isActive, !editorStore.monitorMode.focused,
                  !editorStore.mediaLibraryHasKeyboardFocus,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return event }
            if let textView = event.window?.firstResponder as? NSTextView, textView.isEditable {
                return event
            }
            if event.window?.firstResponder is NSTextField { return event }
            switch event.keyCode {
            case 0: // A
                setTimelineTool(.select)
                return nil
            case 11: // B
                setTimelineTool(.cut)
                return nil
            case 4: // H
                setTimelineTool(timelineTool == .hand ? .select : .hand)
                return nil
            case 3: // F
                guard gestureOwnership.activeIntent == nil else { return event }
                timelineZoomInputCoalescer.cancel()
                zoomTimeline(to: 1, pointerViewportX: nil)
                return nil
            case 45: // N
                isSnappingEnabled.toggle()
                return nil
            case 53 where timelineTool != .select:
                setTimelineTool(.select)
                return nil
            default:
                return event
            }
        }
    }

    func removeTimelineToolKeyMonitor() {
        guard let toolKeyMonitor else { return }
        NSEvent.removeMonitor(toolKeyMonitor)
        self.toolKeyMonitor = nil
    }

    /// Cut: "点哪切哪". Splits whatever clip lies under the click at that
    /// time. The blade stays in hand for the next cut until A or Esc.
    /// Returns false when nothing was cut.
    @discardableResult
    func cutTimeline(atDocumentPoint point: CGPoint, width: CGFloat, duration: TimeInterval) -> Bool {
        guard width > 0, duration > 0 else { return false }
        let rawTime = EditorTimelineMath.clampedTime(atX: Double(point.x), width: Double(width), duration: duration)
        let time = snappedTimelineTime(magneticTime(rawTime, width: width, duration: duration))
        timelineSnap.reset()
        let y = point.y

        if y >= timelineScaleHeight, y < timelineRulerHeight, showsKeyboardRow {
            guard let clip = keyboardRowClips.first(where: { $0.canSplit(at: time) }) else { return false }
            selectKeyboardClip(clip, seek: false)
            editKeyboardTiming(clip, .split, at: time)
            return true
        }

        // Main track.
        if y >= primaryLaneTop, y < primaryLaneTop + primaryTimelineHeight {
            guard let segment = primaryDisplaySegments.first(where: {
                time > $0.outputStart && time < $0.outputEnd
            }) else { return false }
            let outputTime = snappedEditableTime(time, lowerBound: segment.outputStart, upperBound: segment.outputEnd)
            guard outputTime > segment.outputStart + minimumPrimarySegmentDuration,
                  outputTime < segment.outputEnd - minimumPrimarySegmentDuration else { return false }
            splitPrimarySegment(atCutTime: outputTime)
            return true
        }

        // Added-material lanes.
        for lane in upperLanes + lowerLanes where lane.holdsClips {
            let top = laneTop(lane)
            guard y >= top, y < top + laneHeight(lane) else { continue }
            let rows = laneRows(lane)
            let row = min(max(Int((y - top) / max(rowPitch(for: lane), 1)), 0), max(rows.count - 1, 0))
            guard rows.indices.contains(row),
                  let clip = rows[row].last(where: { $0.timing.startTime < time && $0.timing.endTime > time })
            else { return false }
            return splitOverlayClip(clip, at: time)
        }

        // Lens lanes below the recording.
        var top = primaryLaneTop + primaryTimelineHeight + (showsCameraSyncTimeline ? cameraSyncTimelineHeight : 0)
        if showsZoomTimeline {
            if y >= top, y < top + zoomTimelineHeight {
                guard let clip = editorStore.project.zoomAnimations.first(where: {
                    $0.startTime < time && $0.endTime > time
                }) else { return false }
                splitZoomAnimation(id: clip.id, at: time)
                return true
            }
            top += zoomTimelineHeight
        }
        if showsScreenMotionTimeline {
            if y >= top, y < top + motionTimelineHeight {
                guard let clip = editorStore.project.timeline.screenMotionClips.first(where: {
                    $0.timing.startTime < time && $0.timing.endTime > time
                }) else { return false }
                splitMotionClip(track: .screen, id: clip.id, atTime: time)
                return true
            }
            top += motionTimelineHeight
        }
        if showsCameraMotionTimeline, y >= top, y < top + motionTimelineHeight {
            guard let clip = editorStore.project.timeline.cameraMotionClips.first(where: {
                $0.timing.startTime < time && $0.timing.endTime > time
            }) else { return false }
            splitMotionClip(track: .camera, id: clip.id, atTime: time)
            return true
        }
        return false
    }

    @discardableResult
    private func splitOverlayClip(_ clip: TimelineOverlayClip, at time: TimeInterval) -> Bool {
        switch clip.kind {
        case .screenEffect: splitScreenEffectClip(id: clip.id, atTime: time)
        case .mosaic: splitMosaicClip(id: clip.id, atTime: time)
        case .sticker: splitStickerClip(id: clip.id, atTime: time)
        case .animation: splitPostProductionClip(.animation(clip.id), at: time)
        case .audio: splitPostProductionClip(.audioClip(clip.id), at: time)
        case .subtitle: splitPostProductionClip(.subtitle(clip.id), at: time)
        case .video: splitPostProductionClip(.videoClip(clip.id), at: time)
        }
        return true
    }

    /// A transparent layer over every lane while the Cut tool is active: it
    /// owns the click (so nothing is moved by accident), shows scissors and
    /// a hairline at the cut position.
    @ViewBuilder
    func timelineToolOverlay(width: CGFloat, duration: TimeInterval) -> some View {
        if timelineTool == .hand {
            EditorTimelinePanLayer()
                .frame(width: width, height: max(0, timelineDocumentHeight - timelineScaleHeight))
                .offset(y: timelineScaleHeight)
                .zIndex(35)
        } else if timelineTool == .cut {
            // The ruler owns its own clicks and playhead drags in both tools.
            // Keep even the blade's hover and cursor region below it.
            EditorTimelineCutToolLayer { point in
                cutTimeline(atDocumentPoint: point, width: width, duration: duration)
            }
            .frame(width: width, height: max(0, timelineCanvasHeight - timelineScaleHeight))
            .offset(y: timelineScaleHeight)
            .zIndex(35)
        }
    }
}

/// The drag belongs to the viewport, not the document being moved. Use
/// window locations so that scrolling never feeds back into the distance.
private struct EditorTimelinePanLayer: NSViewRepresentable {
    func makeNSView(context: Context) -> PanView { PanView() }
    func updateNSView(_ nsView: PanView, context: Context) {}

    final class PanView: NSView {
        private var start: (pointer: NSPoint, x: CGFloat, y: CGFloat)?
        // Track labels and content share the outer vertical scroll view.
        // The inner AppKit scroll view owns the horizontal media axis.
        private weak var vertical: NSScrollView?

        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: start == nil ? .openHand : .closedHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let scroll = enclosingScrollView else { return }
            vertical = scroll.superview?.enclosingScrollView
            start = (event.locationInWindow, scroll.contentView.bounds.minX, vertical?.contentView.bounds.minY ?? 0)
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start, let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let x = start.x + start.pointer.x - event.locationInWindow.x
            let target = min(max(0, x), max(0, document.bounds.width - clip.bounds.width))
            if target != clip.bounds.minX {
                clip.scroll(to: NSPoint(x: target, y: clip.bounds.minY))
                scroll.reflectScrolledClipView(clip)
            }
            if let vertical, let tracks = vertical.documentView {
                let viewport = vertical.contentView
                let dy = event.locationInWindow.y - start.pointer.y
                let offset = start.y + (tracks.isFlipped ? dy : -dy)
                let y = min(max(0, offset), max(0, tracks.bounds.height - viewport.bounds.height))
                if y != viewport.bounds.minY {
                    viewport.scroll(to: NSPoint(x: viewport.bounds.minX, y: y))
                    vertical.reflectScrolledClipView(viewport)
                }
            }
        }

        override func mouseUp(with event: NSEvent) {
            start = nil
            vertical = nil
            window?.invalidateCursorRects(for: self)
            if visibleRect.contains(convert(event.locationInWindow, from: nil)) { NSCursor.openHand.set() }
        }
    }
}

private struct EditorTimelineCutToolLayer: View {
    let onCut: (CGPoint) -> Void
    @State private var hoverX: CGFloat?

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                if let hoverX {
                    Rectangle()
                        .fill(EditorTheme.accent)
                        .frame(width: 1)
                        .offset(x: hoverX - 0.5)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case let .active(point): hoverX = point.x
                case .ended: hoverX = nil
                }
            }
            .gesture(
                SpatialTapGesture(coordinateSpace: .named(editorTimelineDocumentCoordinateSpace))
                    .onEnded { onCut($0.location) }
            )
            .editorCursor(EditorTimelineScissorsCursor.cursor)
            .accessibilityHidden(true)
    }
}

// MARK: - Lane groups (画面叠加 / 柔化与突出)

extension EditorTimelineView {
    /// Group header in the label column: chevron, name and count.
    func laneGroupLabel(_ group: TimelinePostLane) -> some View {
        let hue = EditorTimelineHue.forLane(.groupHeader(group))
        return EditorTimelineLaneLabel(title: group.title, symbol: group == .layers ? .stack : hue.glyph,
                                       tint: hue.solid, collapsed: timelineLabelsCollapsed,
                                       count: laneGroupClips(group).count,
                                       fold: { toggleLaneGroup(group) }, folded: true)
            .frame(height: laneHeight(.groupHeader(group)))
            .contentShape(Rectangle())
            .contextMenu {
                if group == .effects { clearLaneMenu(.groupHeader(.effects)) }
            }
    }

    func laneGroupTimeline(_ group: TimelinePostLane, width: CGFloat, duration: TimeInterval) -> some View {
        let bands = laneGroupClips(group).map {
            EditorOverviewMarker(start: $0.timing.startTime / max(duration, 0.001),
                                 end: $0.timing.endTime / max(duration, 0.001),
                                 hue: .forKind($0.kind, isEffect: $0.isEffect))
        }
        return foldedTimeline(bands, width: width, height: laneHeight(.groupHeader(group)),
                              duration: duration, key: group.rawValue)
    }

    /// Label column side of the "还有 N 层 · 展开" row (left empty).
    func moreLayersLabel(_ lane: TimelineLane) -> some View {
        Color.clear.frame(height: laneHeight(lane))
    }

    func moreLayersTimeline(_ hidden: Int, width: CGFloat) -> some View {
        Button {
            withAnimation(SpringMotion.settle) { showsAllOverlayLayers = true }
        } label: {
            EditorTimelineMoreLayersLabel(text: String(format: appLocalized("还有 %lld 层 · 展开"), Int64(hidden)))
        }
        .buttonStyle(.plain)
        .frame(width: width, height: laneHeight(.moreLayers(hidden)), alignment: .leading)
        .accessibilityLabel(String(format: appLocalized("还有 %lld 层 · 展开"), Int64(hidden)))
    }

}

private struct EditorTimelineMoreLayersLabel: View {
    let text: String
    @State private var hovered = false

    var body: some View {
        Text(text)
            .font(.appUI(size: 12))
            .foregroundStyle(hovered ? EditorTheme.primaryText : EditorTheme.tertiaryText)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

// MARK: - Cut seams on the main track

extension EditorTimelineView {
    /// Seams are paint only. A full-height merge hit target used to cover
    /// both trim edges; raising a handle inside its clip cannot outrank it.
    @ViewBuilder
    func primarySeams(width: CGFloat, duration: TimeInterval, overview: TimelinePictureOverview) -> some View {
        if gestureOwnership.primaryEdgeID == nil, primaryReorderDraft == nil, draggedPrimarySegmentID == nil {
            let visible = EditorTimelineViewportPresentation.bufferedTimeRange(
                documentWidth: width, duration: duration,
                visibleRange: clampedTimelineVisibleDocumentRange(width: width)
            )
            let height = primaryVideoHeight
            let pointsPerSecond = width / max(duration, 0.001)
            let origin = CGFloat(visible.lowerBound) * pointsPerSecond - 1
            let span = CGFloat(visible.upperBound - visible.lowerBound) * pointsPerSecond + 2
            let junctions = primarySegmentJunctions
            // A single bounded vector path keeps hundreds of cuts out of
            // SwiftUI layout. The interaction layer still owns each seam.
            Path { path in
                for junction in junctions where visible.contains(junction.outputTime)
                    && !overview.compact.contains(junction.nextSegmentID) {
                    let x = CGFloat(junction.outputTime) * pointsPerSecond - origin
                    path.addRoundedRect(in: CGRect(x: x - 1, y: 0, width: 2, height: height),
                                        cornerSize: CGSize(width: 1, height: 1), style: .continuous)
                }
            }
            .fill(EditorTheme.panelSurface)
            .frame(width: span, height: height)
            .offset(x: origin)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

}

// MARK: - Added-material rows and quiet hairlines

extension EditorTimelineView {
    /// One row above or below the recording: a clip lane, a group header or
    /// the "还有 N 层" row.
    @ViewBuilder
    func addedLaneTimeline(_ lane: TimelineLane, width: CGFloat, duration: TimeInterval) -> some View {
        switch lane {
        case let .groupHeader(group):
            laneGroupTimeline(group, width: width, duration: duration)
                .overlay { laneDropHighlight(lane) }
                .transition(.timelineLane)
        case let .moreLayers(hidden):
            moreLayersTimeline(hidden, width: width)
                .overlay { laneDropHighlight(lane) }
                .transition(.timelineLane)
        default:
            postLaneTimeline(lane, width: width, duration: duration)
        }
    }
}

// MARK: - Folded tracks

extension EditorTimelineView {
    static let motionGroupKey = "lens"

    var hasEffectsLane: Bool { showsOverlayTimeline && postLaneClipCount(.effects) > 0 }

    /// A single zoom row in a simple edit should never disappear because
    /// another project had several motion tracks folded together.
    var firstFoldableMotionTrack: EditorTimelineTrackVisibility? {
        let tracks: [EditorTimelineTrackVisibility] = [.zoom, .screenMotion, .cameraMotion]
        let enabled = tracks.filter { visibleTracks.contains($0) }
        return enabled.count > 1 || hasEffectsLane ? enabled.first : nil
    }

    var motionGroupFolded: Bool {
        collapsedTimelineGroupsRaw.contains(Self.motionGroupKey) && firstFoldableMotionTrack != nil
    }

    var foldedMotionLabel: some View {
        let edits = editorStore.project.timeline
        let count = (visibleTracks.contains(.zoom) ? edits.zoomClips.count : 0)
            + (visibleTracks.contains(.screenMotion) ? edits.screenMotionClips.count : 0)
            + (visibleTracks.contains(.cameraMotion) ? edits.cameraMotionClips.count : 0)
            + (hasEffectsLane ? edits.mosaicClips.count + edits.screenEffectClips.count : 0)
        return EditorTimelineLaneLabel(title: "运镜与效果", symbol: .motion, tint: EditorTimelineHue.zoom.solid,
                                       collapsed: timelineLabelsCollapsed, count: count,
                                       fold: { toggleTrackGroup(key: Self.motionGroupKey) }, folded: true)
            .frame(height: motionTimelineHeight)
            .transition(.timelineLane)
    }

    func foldedMotionTimeline(width: CGFloat, duration: Double) -> some View {
        let markers = derivedPresentationCache.overviewMarkers(for: editorStore,
            segments: timelineMap?.segments ?? [], duration: duration)
        let visible = visibleTracks
        let bands = markers.filter {
            switch $0.hue {
            case .zoom: visible.contains(.zoom)
            case .motion3D: visible.contains(.screenMotion)
            case .cameraMotion: visible.contains(.cameraMotion)
            case .screenEffect, .region: !visible.intersection(.overlays).isEmpty
            default: false
            }
        }
        return foldedTimeline(bands, width: width, height: motionTimelineHeight,
                              duration: duration, key: Self.motionGroupKey)
    }

    /// Bound the drawing surface to the viewport even at extreme magnification.
    private func foldedTimeline(_ markers: [EditorOverviewMarker], width: CGFloat, height: CGFloat,
                                duration: Double, key: String) -> some View {
        let range = clampedTimelineVisibleDocumentRange(width: width)
        let gap = recordingDropPreview.gap
        return Canvas { context, _ in
            for marker in markers {
                let span = TimelineProjectedClip(start: marker.start * duration, end: marker.end * duration,
                    scale: width / max(duration, 0.001), minimum: 3, gap: gap)
                guard span.x <= range.upperBound, span.x + span.width >= range.lowerBound else { continue }
                let rect = CGRect(x: span.x - range.lowerBound, y: height / 2 - 3,
                                  width: span.width, height: 6)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(marker.hue.occupancy))
            }
        }
        .frame(width: max(1, range.upperBound - range.lowerBound), height: height)
        .offset(x: range.lowerBound)
        .frame(width: width, height: height, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(timelineMarqueeGesture(width: width, duration: duration) { _ in
            toggleTrackGroup(key: key)
        })
    }
}
