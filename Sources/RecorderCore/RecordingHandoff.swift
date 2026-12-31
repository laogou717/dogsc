import Foundation

extension RecordingSegmentBoundary {
    var changesRecording: Bool {
        guard let previous, let segment, previous.media == nil, segment.media == nil else { return false }
        return previous.resolvedSourceID != segment.resolvedSourceID
    }

    func isAtOrAfter(_ time: Double) -> Bool {
        start >= time || TimelineMediaPlan.isSameBoundary(start, time)
    }

    /// Only an authored move across the cut shares a coordinate system.
    /// Test at the cut, not at the playhead: even a short move must not
    /// switch the base framing policy halfway through the settling window.
    func carriesFraming(zooms: ZoomAnimationTrack, spatial: ScreenMotionTrack) -> Bool {
        if let zoom = zooms.activeClip(at: start), !isAtOrAfter(zoom.endTime),
           zoom.startTime < start || zooms.adjacentPreviousClip(to: zoom) != nil { return true }
        if let pose = spatial.activeClip(at: start), !isAtOrAfter(pose.timing.endTime),
           pose.timing.startTime < start || spatial.adjacentPreviousClip(to: pose) != nil { return true }
        return spatial.junction(at: start, zooms: zooms)?.isBlending(at: start) == true
    }
}

public extension RecorderProject {
    /// The media loader and the scene evaluator use the same eligibility
    /// rules. Changing a target scale or focus does not require decoding again.
    var recordingMatchCuts: Set<UUID> {
        guard !additionalSources.isEmpty, zoomAnimations.count >= 2,
              case .edited = timeline.sourceSequence else { return [] }
        let zooms = ZoomAnimationTrack(zoomAnimations).forTarget(.recording)
        let spatial = ScreenMotionTrack(timeline.screenMotionClips)
        var cuts = Set<UUID>()
        for clip in zooms.animations {
            let edge = timeline.recordingSegmentBoundary(atOutputTime: clip.startTime)
            if let id = RecordingHandoff(at: clip.startTime, boundary: edge, project: self,
                clip: clip, track: zooms, motion: edge.segment?.sceneStyle?.motion ?? motion,
                spatial: spatial, matches: [:])?.measurementID {
                cuts.insert(id)
            }
        }
        return cuts
    }
}

/// Only an explicitly connected pair of recording zooms can bridge two
/// different screens. The cursor itself is always the new take's real input.
struct RecordingHandoff {
    let measurementID: UUID?
    let region: NormalizedCrop?
    let edge: RecordingSegmentBoundary
    let prior: RecordingSegment
    let duration: TimeInterval

    init?(at time: Double, boundary: RecordingSegmentBoundary, project: RecorderProject,
          clip: ZoomAnimationClip?, track: ZoomAnimationTrack, motion: MotionStyle,
          spatial: ScreenMotionTrack, matches: [UUID: NormalizedCrop]) {
        guard let clip, clip.paceMode != .pullBack, clip.enterProgressOffset == 0,
              abs(clip.startTime - boundary.start) < 0.000_001,
              boundary.changesRecording, let current = boundary.segment, let prior = boundary.previous
        else { return nil }
        let entry = clip.handoffDuration(motion: motion)
        guard entry > 0.001, time < clip.startTime + entry,
              let previous = track.adjacentPreviousClip(to: clip),
              project.source(current.resolvedSourceID)?.capture.source != .cameraOnly,
              project.source(prior.resolvedSourceID)?.capture.source != .cameraOnly else { return nil }

        // Don't start a correction and then drop it midway through an
        // independently animated 3D pose (or pick it up after the pose).
        if let pose = spatial.lastStartedClip(at: (clip.startTime + entry).nextDown),
           pose.timing.startTime >= boundary.start || pose.timing.effectEndTime > boundary.start ||
           pose.timing.returnDuration == 0 { return nil }
        self.edge = boundary
        self.prior = prior
        duration = min(0.36, current.outputDuration, entry)
        // A crop or an intervening cut changes the coordinate system. Never
        // leave a registration transform half applied when that clip ends.
        let canMeasure = current.mediaRotation == nil && prior.mediaRotation == nil &&
            current.outputDuration + 1e-6 >= entry &&
            project.resolvedCrop(for: prior) == .full && project.resolvedCrop(for: current) == .full
        measurementID = canMeasure ? current.id : nil
        region = canMeasure ? matches[current.id].flatMap { $0.canFrameRecording(at: previous.scale) ? $0 : nil } : nil
    }

    /// A new pointer stream changes the target, not the instantaneous focal
    /// plane. Sample the retained side of the cut even on a random seek.
    func focus(at time: Double, target: CompositionPoint, screen: FrameScreenScene,
               project: RecorderProject, pointer: ProjectPointerTrack?,
               aspects: RecordingAspectTransitions? = nil, sourceAspect: Double = 1) -> CompositionPoint {
        guard let pointer, let p = SegmentAppearanceTransition.progress(at: max(time, edge.start),
            boundary: edge.start, duration: duration) else { return target }
        let probe = edge.start - min(prior.outputDuration / 2, 0.000_01)
        let tail = pointer.evaluation(at: probe,
            motion: prior.sceneStyle?.motion ?? project.motion, style: prior.sceneStyle?.cursor ?? project.cursorStyle)
        guard let point = tail.cursor?.location ?? tail.position else { return target }
        let oldCrop = project.resolvedCrop(for: prior).clamped()
        var local = NormalizedPoint(x: (point.x - oldCrop.x) / oldCrop.width, y: (point.y - oldCrop.y) / oldCrop.height)
        if let rotation = prior.mediaRotation {
            let aspect = aspects?.sourceAspectRatio(atOutputTime: probe, sourceID: prior.resolvedSourceID) ?? sourceAspect
            local = MediaRotation.Transform(rotation: rotation, sourceAspect: aspect * oldCrop.width / oldCrop.height)
                .forward(local)
        }
        guard (0...1).contains(local.x), (0...1).contains(local.y) else { return target }
        let box = region ?? .full
        let content = screen.sourceContentRect
        let x = content.x + content.width * (box.x + box.width * local.x)
        let y = content.y + content.height * (box.y + box.height * local.y)
        return CompositionPoint(x: x + (target.x - x) * p, y: y + (target.y - y) * p)
    }
}

extension NormalizedCrop {
    func canFrameRecording(at scale: Double) -> Bool {
        self == clamped() && abs(width - height) < 1e-6 && scale <= 6 * width
    }
}

extension ZoomAnimationClip {
    func handoffDuration(motion: MotionStyle) -> TimeInterval {
        guard paceMode == .hold else { return duration }
        return min(duration, enterDuration > 0.001 ? enterDuration : motion.defaultZoomTransitionDuration)
    }
}

/// A cut in the *exit* of a zoom changes the rest position, not its clock.
/// Work in canvas pixels. A viewport scale of 1.6 on a window does not mean
/// 1.6 on the new display, which can already have a large authored scale.
struct RecordingZoomReturn {
    struct Cut {
        let start: Double
        let previous: RecordingSegment
    }

    let first: Cut
    /// Collected backwards from the playhead, usually empty.
    let laterCuts: [Cut]
    var previous: RecordingSegment { first.previous }

    func apply(to screen: inout ScreenSceneEvaluation, project: RecorderProject, zooms: ZoomAnimationTrack,
               motion: MotionStyle, spatial: ScreenMotionTrack, pointer: ProjectPointerTrack?,
               aspects: RecordingAspectTransitions?, sourceAspect: Double, layoutAspect: Double?,
               size: CompositionSize, styleScale: Double) {
        guard screen.zoom.framingProgress > 0 else { return }
        func endpoint(_ cut: Cut) -> ScreenSceneEvaluation {
            let (start, previous) = (cut.start, cut.previous)
            let probe = start - min(previous.outputDuration / 2, TimelineMediaPlan.boundaryProbeOffset)
            let prior = project.sceneProject(for: previous)
            let aspect = aspects?.sourceAspectRatio(atOutputTime: probe, sourceID: previous.resolvedSourceID)
                ?? sourceAspect
            let focus = zooms.activeClip(at: probe).flatMap { clip -> NormalizedPoint? in
                guard clip.origin == .automatic else { return nil }
                return pointer?.automaticCameraFocus(at: probe, clip: clip, motion: motion, crop: prior.canvas.crop)
            }
            // Only evaluate geometry. No outgoing video frame is requested.
            return CompositionSceneEvaluator.evaluate(
                project: prior, time: start, canvasWidth: size.width, canvasHeight: size.height,
                sourceAspectRatio: aspect, layoutAspectRatio: layoutAspect, styleScale: styleScale,
                automaticZoomFocus: focus, zoomTrack: zooms, screenMotionTrack: spatial,
                zoomMotion: motion, mediaTransform: previous.mediaRotation.map {
                    let crop = prior.canvas.crop.clamped()
                    return .init(rotation: $0, sourceAspect: aspect * crop.width / crop.height)
                }).screen
        }

        var outgoing = endpoint(first)
        // Another short shot can finish before the original return does.
        // Carry its actual pose across that edit, without resetting the clock.
        for cut in laterCuts.reversed() {
            var next = endpoint(cut)
            interpolate(from: outgoing, to: &next)
            outgoing = next
        }
        interpolate(from: outgoing, to: &screen)
    }

    private func interpolate(from outgoing: ScreenSceneEvaluation, to screen: inout ScreenSceneEvaluation) {
        let weight = screen.zoom.framingProgress
        let atCut = outgoing.zoom.framingProgress
        guard atCut > 1e-9 else { return }
        // A frame-aligned zoom can end just before a fractional edit. Keep
        // only the remaining part of the authored curve, including split exits.
        let remaining = min(weight / atCut, 1)
        func interpolate(_ old: Double, _ rest: Double) -> Double {
            rest + (old - rest) * remaining
        }
        let from = outgoing.finalRect
        let rest = screen.baseRect
        let rect = CompositionRect(
            x: interpolate(from.x, rest.x), y: interpolate(from.y, rest.y),
            width: interpolate(from.width, rest.width), height: interpolate(from.height, rest.height))
        let zoom = screen.viewport.scale
        screen.finalCornerRadius = interpolate(outgoing.finalCornerRadius, screen.finalCornerRadius / zoom)
        screen.finalBorderWidth = interpolate(outgoing.finalBorderWidth, screen.finalBorderWidth / zoom)
        screen.finalRect = rect
        screen.viewport = ZoomViewportTransform(
            scale: min(rect.width / rest.width, rect.height / rest.height),
            translation: .init(x: (rect.midX - rest.midX) / rest.width, y: (rect.midY - rest.midY) / rest.height))
    }
}
