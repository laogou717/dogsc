import AppKit
import SwiftUI

/// Shared timeline geometry, frame snapping and gesture lifecycle. Keeping
/// these responsibilities outside the zoom lane prevents zoom editing from
/// becoming the owner of transport behavior used by every visible track.
extension EditorTimelineView {
    var timelineCanvasHeight: CGFloat {
        timelineRulerHeight + primaryTimelineHeight
            + (motionGroupFolded || showsZoomTimeline ? zoomTimelineHeight : 0)
            + (showsCameraSyncTimeline ? cameraSyncTimelineHeight : 0)
            + (showsScreenMotionTimeline ? motionTimelineHeight : 0)
            + (showsCameraMotionTimeline ? motionTimelineHeight : 0)
            + postLanesHeight
    }

    // Keep a readable minimum. Extra tracks scroll vertically rather than
    // compressing text and trim targets to the height of a hairline.
    var trackScale: CGFloat {
        let natural = naturalTracksHeight
        return Self.resolvedTrackScale(natural: natural, viewport: timelineViewportHeight, ruler: timelineRulerHeight)
    }

    static func resolvedTrackScale(natural: CGFloat, viewport: CGFloat, ruler: CGFloat) -> CGFloat {
        let available = viewport - ruler
        guard natural > 0, available > 0 else { return 1 }
        // Extra panel space belongs below the last row. A change of
        // visible lanes must not enlarge the picture or its waveform.
        let padding = 2 * EditorTimelineClipGeometry.pictureInset
        return min(max((available - padding) / max(1, natural - padding), 0.86), 1)
    }

    /// The monitor and ruler follow explicit track visibility, not the number
    /// of clips that happen to overlap at a given edit. Packed rows still
    /// contribute to timelineCanvasHeight and remain vertically scrollable.
    var naturalTracksHeight: CGFloat {
        // Lane rows only change when the overlay clips do (cached), so the
        // cheap identity of the clip cache plus visibility is a sound key.
        _ = overlayTimelineClips
        let key = EditorTimelineDerivedPresentationCache.NaturalHeightKey(
            recordingLane: playbackController.voiceover.recordingLane,
            tracks: visibleTracks.rawValue, hidden: hiddenPostLanesRaw + "#" + laneGroupLayoutKey + "#drop:\(draggingVisual)-\(draggingSound)",
            cameraSync: showsCameraSyncTimeline, primary: basePrimaryVideoHeight,
            motion: baseMotionHeight, overlays: derivedPresentationCache.overlayGeneration
        )
        return derivedPresentationCache.naturalTracksHeight(key: key) {
            basePrimaryVideoHeight + 2 * EditorTimelineClipGeometry.pictureInset
                + (motionGroupFolded || showsZoomTimeline ? baseMotionHeight : 0)
                + (showsCameraSyncTimeline ? 62 : 0)
                + (showsScreenMotionTimeline ? baseMotionHeight : 0)
                + (showsCameraMotionTimeline ? baseMotionHeight : 0)
                + (upperLanes + lowerLanes).reduce(0) { $0 + baseRowPitch(for: $1) }
        }
    }

    var baseMotionHeight: CGFloat { layout.value(regular: 38, compact: 35) }
    var basePrimaryVideoHeight: CGFloat { layout.value(regular: 88, compact: 63) }

    var cameraSyncTimelineHeight: CGFloat { 62 * trackScale }
    var motionTimelineHeight: CGFloat { baseMotionHeight * trackScale }
    var zoomTimelineHeight: CGFloat { baseMotionHeight * trackScale }
    var zoomBarHeight: CGFloat { zoomTimelineHeight - 2 * TimelineRowMetrics.inset(for: zoomTimelineHeight) }
    // Keep the scrub ruler in place when the first or last bookmark changes.
    var timelineMarkerHeight: CGFloat { TimelineMarkerStrip.height }
    var timelineScaleHeight: CGFloat { timelineMarkerHeight + layout.value(regular: 32, compact: 28) }
    // The temporary row shares the ruler's fixed-height region. Everything
    // below (including native hit testing and drag previews) uses this origin.
    var keyboardRowHeight: CGFloat { showsKeyboardRow ? layout.value(regular: 34, compact: 30) : 0 }
    var timelineRulerHeight: CGFloat { timelineScaleHeight + keyboardRowHeight }
    var timelineControlsHeight: CGFloat { layout.value(regular: 48, compact: 42) }
    var timelineOverviewHeight: CGFloat { layout.value(regular: 30, compact: 26) }
    var timelineDividerHeight: CGFloat { 1 }
    var timelineLabelWidth: CGFloat {
        if timelineLabelsCollapsed { return 52 }
        if AppLocalization.shared.locale.language.languageCode?.identifier == "en" { return 146 }
        return (hasEffectsLane || showsCameraSyncTimeline) ? 128 : 106
    }
    /// What the tracks need at their natural size (never the scaled size,
    /// which depends on the panel and would feed back into it).
    var preferredPanelHeight: CGFloat {
        timelineRulerHeight + naturalTracksHeight
            + timelineControlsHeight + timelineOverviewHeight + timelineDividerHeight
            + layout.value(regular: 16, compact: 0)
    }
    // Compact windows use one row geometry for drawing, labels and hit testing.
    var primaryTimelineHeight: CGFloat { primaryVideoHeight + 2 * EditorTimelineClipGeometry.pictureInset }
    var waveformContentHeight: CGFloat { primaryVideoHeight }
    // Display mode changes the contents, never the workspace geometry.
    var primaryVideoHeight: CGFloat { basePrimaryVideoHeight * trackScale }
    var timelineViewportHeight: CGFloat {
        max(panelHeight - timelineControlsHeight - timelineOverviewHeight - timelineDividerHeight, 80)
    }
    var timelineDocumentHeight: CGFloat { max(timelineCanvasHeight, timelineViewportHeight) }
    var timelineHeight: CGFloat { panelHeight }

    func seekTimeline(to time: TimeInterval) {
        seekToEditPoint(snappedTimelineTime(time))
    }

    /// A retimed clip can start between project grid ticks. Rounding an
    /// authored cut backwards would land on the preceding clip.
    func seekToEditPoint(_ time: TimeInterval) {
        playbackController.seek(to: time, pausing: true)
        scrollTimelineToEndpointIfNeeded(time)
    }

    var timelineFrameDuration: TimeInterval {
        let sourceID = mediaSession.sourceID(at: playbackController.latestOutputTime)
        let frameRate = max(editorStore.project.captureFrameRate(for: sourceID).rawValue, 1)
        return 1 / Double(frameRate)
    }

    func snappedToProjectFrame(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        return (time / timelineFrameDuration).rounded() * timelineFrameDuration
    }

    /// Snap ordinary playhead/edit positions to the project frame grid while
    /// preserving the media's exact final duration even when it is not an
    /// integer multiple of the nominal frame interval.
    func snappedTimelineTime(_ time: TimeInterval) -> TimeInterval {
        let clamped = min(max(time.isFinite ? time : 0, 0), timelineDuration)
        if clamped <= timelineFrameDuration / 2 { return 0 }
        if timelineDuration - clamped <= timelineFrameDuration / 2 {
            return timelineDuration
        }
        return min(max(snappedToProjectFrame(clamped), 0), timelineDuration)
    }

    func snappedEditableTime(
        _ time: TimeInterval,
        lowerBound: TimeInterval,
        upperBound: TimeInterval
    ) -> TimeInterval {
        let lower = min(lowerBound, upperBound)
        let upper = max(lowerBound, upperBound)
        let clamped = min(max(time, lower), upper)
        if clamped - lower <= timelineFrameDuration / 2 { return lower }
        if upper - clamped <= timelineFrameDuration / 2 { return upper }
        return min(max(snappedToProjectFrame(clamped), lower), upper)
    }

    func scrollTimelineToEndpointIfNeeded(_ time: TimeInterval) {
        guard let scrollView = timelineScrollView else { return }
        let viewportWidth = scrollView.contentView.bounds.width
        let documentWidth = max(
            scrollView.documentView?.bounds.width ?? timelineContentWidth,
            viewportWidth
        )
        let targetX: CGFloat?
        if time <= 0.000_001 {
            targetX = 0
        } else if timelineDuration - time <= 0.000_001 {
            targetX = max(documentWidth - viewportWidth, 0)
        } else {
            targetX = nil
        }
        guard let targetX else { return }
        scrollView.contentView.scroll(
            to: NSPoint(x: targetX, y: scrollView.documentVisibleRect.origin.y)
        )
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func beginTimelineGesture(_ intent: EditorTimelineGestureIntent) -> Bool {
        if gestureOwnership.activeIntent == nil {
            interactionMotion.surface?.cancel()
            timelineSnap.reset()
        }
        return gestureOwnership.begin(intent)
    }

    func endTimelineGesture(_ intent: EditorTimelineGestureIntent) {
        guard gestureOwnership.activeIntent == intent else { return }
        gestureOwnership.end(intent)
        timelineInteractionID = nil
        timelineSnap.reset()
    }

    func cancelActiveTimelineGesture() {
        interactionMotion.reset()
        cancelTimelineMarquee()
        if gestureOwnership.activeIntent?.seeksDuringDrag == true {
            playbackController.endScrubbing()
        }
        rulerPress = nil
        primaryPointerSession = nil
        gestureOwnership.cancel()
        timelineSnap.reset()
        endPrimarySegmentDrag()
        primaryTrimDraft = nil
        primaryRetimeDraft = nil
        manualZoomDragStart = nil
        manualZoomDragEnd = nil
        liftedEffectID = nil
        zoomGestureOrigin = nil
        zoomTrackDrag = nil
        motionGestureOrigin = nil
        motionTrackDrag = nil
        motionCreateDrag = nil
        overlayPointerPress = nil
        overlayGroupOriginals = [:]
        overlayTimelineDrag = nil
        overlayUsesSurface = false
        overlayDragTarget = nil
        overlayDragOffsetY = 0
        overlayDragOriginY = nil
        clearMediaDrop()
        overlayCreateRange = nil
        overlayCreateStart = nil
        overlayCreateLane = nil
        // Recovery is allowed to retire its own draft only. A delayed mouse-up
        // must never cancel a crop/inspector interaction started since then.
        if let owned = timelineInteractionID, editorStore.interaction?.id == owned {
            editorStore.cancelInteraction()
        }
        timelineInteractionID = nil
    }

    func stepTimeline(byFrames frames: Int) {
        seekTimeline(to: playbackTime + Double(frames) * timelineFrameDuration)
    }
}
