import Foundation

public struct ProjectPointerTrackSegment: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sourceID: UUID
    public let outputRange: MediaTimeRange
    public let track: PointerTrack
    public let firstClickTime: TimeInterval?
    public let lastClickTime: TimeInterval?
    public let startsAfterSourceDiscontinuity: Bool

    public init(
        id: UUID,
        outputRange: MediaTimeRange,
        track: PointerTrack,
        startsAfterSourceDiscontinuity: Bool = false,
        sourceID: UUID = RecordingSource.primaryID
    ) {
        self.id = id
        self.sourceID = sourceID
        self.outputRange = outputRange
        self.track = track
        self.startsAfterSourceDiscontinuity = startsAfterSourceDiscontinuity
        firstClickTime = track.events.first {
            $0.time >= outputRange.start
                && ($0.kind == .leftClick || $0.kind == .rightClick)
        }?.time
        lastClickTime = track.events.last {
            $0.time < outputRange.end
                && ($0.kind == .leftClick || $0.kind == .rightClick)
        }?.time
    }
}

private struct AutomaticCameraFocusCacheKey: Hashable {
    let clipID: UUID
    let startTime: TimeInterval
    let endTime: TimeInterval
    let scale: Double
    let focusX: Double
    let focusY: Double
    let enterDuration: TimeInterval
    let enterProgressOffset: Double
    let screenStyle: String
    let mass: Double
    let stiffness: Double
    let damping: Double
}

private struct AutomaticCameraFocusSample: Sendable {
    let time: TimeInterval
    let focus: NormalizedPoint
}

public struct ProjectPointerTrack: Equatable, Sendable {
    private static let minCutBridgeDuration: TimeInterval = 0.28
    private static let maxCutBridgeDuration: TimeInterval = 0.44
    private static let bridgeVelocityStep: TimeInterval = 1.0 / 60.0
    private static let preCutClickClearance: TimeInterval = 0.04
    private static let endpointEpsilon: TimeInterval = 1.0 / 10_000.0

    public let segments: [ProjectPointerTrackSegment]

    let keyboardIndex: KeyboardHintIndex
    public let keyboardMarkers: [KeyboardMarker]
    public var hasKeyboardActivity: Bool { !keyboardMarkers.isEmpty }

    public func openingFocus() -> NormalizedPoint? {
        guard let first = segments.first, first.outputRange.start <= 0.0001,
              let t = first.firstClickTime, t <= 5, t < first.outputRange.end else { return nil }
        return first.track.events(from: t, through: t).first {
            $0.kind == .leftClick || $0.kind == .rightClick
        }?.location
    }
    private let automaticCameraRanges: [MediaTimeRange]
    private let cursorActivityTimes: [TimeInterval]
    let lensCache = RecordingLensCache()
    private let automaticCameraFocusCache: BoundedMemoizationCache<
        AutomaticCameraFocusCacheKey,
        [AutomaticCameraFocusSample]
    >

    @available(*, deprecated, message: "Use eventsBySource; pointer data must be scoped to a recording.")
    public init(timelineMap: TimelineMap, sourceEvents: [PointerEventRecord]) {
        self.init(timelineMap: timelineMap, eventsBySource: [RecordingSource.primaryID: sourceEvents])
    }

    public init(timelineMap: TimelineMap, eventsBySource: [UUID: [PointerEventRecord]]) {
        var discontinuities = Set<UUID>()
        let recording = timelineMap.segments.filter { $0.media == nil }
        for (index, segment) in recording.enumerated() {
            let previousEnd = index > 0 ? recording[index - 1].sourceEnd : 0
            if abs(segment.sourceStart - previousEnd) > Self.endpointEpsilon
                || (index > 0 && recording[index - 1].sourceID != segment.sourceID) {
                discontinuities.insert(segment.id)
            }
        }
        segments = timelineMap.mapPointerEventSegments(eventsBySource: eventsBySource, joinContiguous: true).map {
            ProjectPointerTrackSegment(
                id: $0.id,
                outputRange: $0.outputRange,
                track: PointerTrack($0.events),
                startsAfterSourceDiscontinuity: discontinuities.contains($0.id),
                sourceID: $0.sourceID
            )
        }
        keyboardMarkers = Self.makeKeyboardMarkers(segments, map: timelineMap)
        keyboardIndex = KeyboardHintIndex(map: timelineMap)
        var ranges: [MediaTimeRange] = []
        var runStart = 0
        while runStart < segments.count {
            var runEnd = runStart
            while runEnd + 1 < segments.count,
                  segments[runEnd + 1].sourceID == segments[runStart].sourceID,
                  abs(segments[runEnd].outputRange.end - segments[runEnd + 1].outputRange.start) <= Self.endpointEpsilon {
                runEnd += 1
            }
            let start = segments[runStart].outputRange.start
            let range = MediaTimeRange(start: start, duration: segments[runEnd].outputRange.end - start)!
            ranges.append(contentsOf: repeatElement(range, count: runEnd - runStart + 1))
            runStart = runEnd + 1
        }
        automaticCameraRanges = ranges
        var activity: [TimeInterval] = []
        var previous: NormalizedPoint?
        var previousEnd: TimeInterval?
        var previousSourceID: UUID?
        for segment in segments {
            if previousSourceID != segment.sourceID { previous = nil }
            if let previousEnd, segment.outputRange.start > previousEnd + Self.endpointEpsilon {
                previous = nil
            }
            for event in segment.track.events where event.time >= segment.outputRange.start {
                let moved = previous.map {
                    abs($0.x - event.location.x) > 0.000_001 || abs($0.y - event.location.y) > 0.000_001
                } ?? true
                if moved || event.kind != .move { activity.append(event.time) }
                previous = event.location
            }
            previousEnd = segment.outputRange.end
            previousSourceID = segment.sourceID
        }
        cursorActivityTimes = activity
        automaticCameraFocusCache = BoundedMemoizationCache(capacity: 4)
    }

    public static func == (lhs: ProjectPointerTrack, rhs: ProjectPointerTrack) -> Bool {
        lhs.segments == rhs.segments && lhs.keyboardMarkers == rhs.keyboardMarkers && lhs.keyboardIndex.clocks == rhs.keyboardIndex.clocks
    }

    public func prewarmCursorSpring(motion: MotionStyle) {
        guard motion.cursor == .smooth || motion.cursor == .glide else { return }
        for segment in segments {
            guard !Task<Never, Never>.isCancelled else { return }
            segment.track.prewarmCursorSpring(motion: motion)
        }
    }

    private func firstActivity(after time: TimeInterval) -> Int {
        var lo = 0, hi = cursorActivityTimes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cursorActivityTimes[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    public func hidesCursor(throughout range: MediaTimeRange, style: CursorStyle) -> Bool {
        if style.assetID == .hidden { return true }
        guard style.hideWhenIdle else { return false }
        let next = firstActivity(after: range.start)
        return next > 0 && range.start - cursorActivityTimes[next - 1] > style.idleDelay
            && (next == cursorActivityTimes.count || cursorActivityTimes[next] >= range.end)
    }

    public func evaluation(
        at outputTime: TimeInterval,
        motion: MotionStyle = MotionStyle(),
        style: CursorStyle = CursorStyle(),
        automaticEntry: ZoomAnimationClip? = nil
    ) -> PointerTrackEvaluation {
        guard let segmentIndex = segmentIndex(at: outputTime) else {
            return PointerTrackEvaluation(position: nil, cursor: nil)
        }
        let segment = segments[segmentIndex]
        var segmentStyle = style
        segmentStyle.hideWhenIdle = false
        var current = segment.track.evaluation(at: outputTime, motion: motion, style: segmentStyle)
        if style.hideWhenIdle {
            let lo = firstActivity(after: outputTime)
            if lo > 0, outputTime - cursorActivityTimes[lo - 1] > style.idleDelay {
                current.cursor = nil
            }
        }
        if let automaticEntry,
           automaticEntry.enterDuration <= 0.001,
           automaticEntryStartsAfterCut(automaticEntry),
           abs(automaticEntry.startTime - segment.outputRange.start) <= Self.endpointEpsilon {
            return current
        }
        let bridgedPosition: NormalizedPoint?
        if segmentIndex > segments.startIndex,
           let incoming = cutBridgePosition(
               at: outputTime,
               seamIndex: segmentIndex,
               motion: motion,
               style: segmentStyle
           ) {
            bridgedPosition = incoming
        } else if segmentIndex + 1 < segments.endIndex,
                  let outgoing = cutBridgePosition(
                      at: outputTime,
                      seamIndex: segmentIndex + 1,
                      motion: motion,
                      style: segmentStyle
                  ) {
            bridgedPosition = outgoing
        } else {
            bridgedPosition = nil
        }
        guard let bridgedPosition else {
            return current
        }
        var bridgedCursor = current.cursor
        bridgedCursor?.location = bridgedPosition
        bridgedCursor?.velocity = .zero
        return PointerTrackEvaluation(
            position: bridgedPosition,
            cursor: bridgedCursor
        )
    }

    public func automaticEntryStartsAfterCut(_ clip: ZoomAnimationClip) -> Bool {
        guard clip.origin == .automatic,
              let index = segmentIndex(at: clip.startTime) else { return false }
        let segment = segments[index]
        return segment.startsAfterSourceDiscontinuity
            && abs(segment.outputRange.start - clip.startTime) <= Self.endpointEpsilon
    }

    public func automaticCameraFocus(
        at outputTime: TimeInterval,
        clip: ZoomAnimationClip,
        motion: MotionStyle = MotionStyle(),
        crop: NormalizedCrop = .full
    ) -> NormalizedPoint {
        automaticCameraPose(at: outputTime, clip: clip, motion: motion, crop: crop).focus
    }

    public func automaticScreenFocus(
        at time: Double, clip: ScreenMotionClip, motion: MotionStyle, crop: NormalizedCrop
    ) -> NormalizedPoint {
        automaticScreenPose(at: time, clip: clip, motion: motion, crop: crop).focus
    }

    func automaticScreenPose(
        at time: Double, clip: ScreenMotionClip, motion: MotionStyle, crop: NormalizedCrop
    ) -> LensPose {
        var proxy = clip.automaticFocusProxyClip()
        let crop = crop.clamped()
        let lookup = min(max(time, proxy.startTime), max(proxy.startTime, proxy.endTime.nextDown))
        guard let index = segmentIndex(at: lookup),
              !segments[index].track.events.isEmpty else {
            return LensPose(focus: clip.followReference ?? clip.target.position)
        }
        proxy.focus = .init(x: crop.x + 0.5 * crop.width, y: crop.y + 0.5 * crop.height)
        var pose = automaticCameraPose(at: time, clip: proxy, motion: motion, crop: crop, projected: true)
        if crop == .full { return pose }
        func local(_ point: NormalizedPoint) -> NormalizedPoint {
            NormalizedPoint(x: (point.x - crop.x) / crop.width, y: (point.y - crop.y) / crop.height).constrained(to: 0)
        }
        pose.focus = local(pose.focus)
        pose.opticalFocus = pose.opticalFocus.map(local)
        return pose
    }

    func automaticCameraPose(
        at outputTime: TimeInterval, clip: ZoomAnimationClip, motion: MotionStyle, crop: NormalizedCrop,
        projected: Bool = false
    ) -> LensPose {
        let lookupTime = min(max(outputTime, clip.startTime), max(clip.startTime, clip.endTime.nextDown))
        var clip = clip
        if let index = segmentIndex(at: lookupTime) {
            let range = automaticCameraRanges[index]
            if clip.startTime < range.start {
                clip.startTime = range.start
                if let first = segmentIndex(at: range.start) {
                    clip.focus = segments[first].track.events.first?.location ?? clip.focus
                }
                clip.enterDuration = 0
                clip.enterProgressOffset = 0
            }
            clip.endTime = min(clip.endTime, range.end)
        }
        let baseFocus = clip.focus.constrained(to: ZoomViewportTransform.focusEdgeInset)
        guard clip.origin == .automatic,
              outputTime.isFinite,
              clip.endTime > clip.startTime else {
            return LensPose(focus: baseFocus)
        }
        if motion.lens.mode != .classic, clip.usesRecordingLens {
            return lensPose(at: lookupTime, clip: clip, lens: motion.lens, crop: crop.clamped(), projected: projected)
        }
        let key = AutomaticCameraFocusCacheKey(
            clipID: clip.id,
            startTime: clip.startTime,
            endTime: clip.endTime,
            scale: clip.scale,
            focusX: baseFocus.x,
            focusY: baseFocus.y,
            enterDuration: clip.enterDuration,
            enterProgressOffset: clip.enterProgressOffset,
            screenStyle: motion.screen.rawValue,
            mass: motion.screenSpringMass,
            stiffness: motion.screenSpringStiffness,
            damping: motion.screenSpringDamping
        )
        let samples = automaticCameraFocusCache.value(for: key) {
            makeAutomaticCameraFocusSamples(
                clip: clip,
                baseFocus: automaticEntryFocus(for: clip, fallback: baseFocus),
                motion: motion
            )
        }
        return LensPose(focus: interpolatedAutomaticCameraFocus(
            at: min(max(outputTime, clip.startTime), clip.endTime),
            samples: samples,
            fallback: baseFocus
        ))
    }

    private func automaticEntryFocus(
        for clip: ZoomAnimationClip,
        fallback: NormalizedPoint
    ) -> NormalizedPoint {
        guard (clip.enterProgressOffset <= Self.endpointEpsilon || automaticEntryStartsAfterCut(clip)),
              let index = segmentIndex(at: clip.startTime) else { return fallback }
        let segment = segments[index]
        let entryEnd = min(
            clip.startTime + min(max(clip.enterDuration, 0), clip.duration),
            segment.outputRange.end
        )
        let entryClick = segment.track.events(from: clip.startTime, through: entryEnd)
            .first {
                $0.time < segment.outputRange.end
                    && ($0.kind == .leftClick || $0.kind == .rightClick)
            }
        let focus = entryClick?.location ?? Self.interpolatedRawPosition(
            at: clip.startTime, in: segment.track.events
        )
        return focus?.constrained(to: ZoomViewportTransform.focusEdgeInset) ?? fallback
    }

    private func makeAutomaticCameraFocusSamples(
        clip: ZoomAnimationClip,
        baseFocus: NormalizedPoint,
        motion: MotionStyle
    ) -> [AutomaticCameraFocusSample] {
        let interval = 1.0 / 120.0
        let visibleHalfSpan = 1 / (2 * max(clip.scale, 1))
        let restAreaInsetRatio = 0.22
        let restAreaHalfSpan = max(
            visibleHalfSpan - (2 * visibleHalfSpan) * restAreaInsetRatio,
            0.01
        )
        let followStart = min(
            clip.startTime + min(max(clip.enterDuration, 0), clip.duration),
            clip.endTime
        )
        let mass = max(motion.screenSpringMass, 0.01)
        let stiffness = max(motion.screenSpringStiffness, 0.01)
        let damping = max(motion.screenSpringDamping, 0.01)

        var position = baseFocus
        var target = baseFocus
        var velocityX = 0.0
        var velocityY = 0.0
        var sampleTime = clip.startTime
        var result = [AutomaticCameraFocusSample(time: sampleTime, focus: position)]
        result.reserveCapacity(max(Int(clip.duration / interval) + 2, 1))

        while sampleTime < clip.endTime {
            guard let index = segmentIndex(at: sampleTime) else { break }
            let segment = segments[index]
            let nextTime = min(sampleTime + interval, clip.endTime, segment.outputRange.end)
            guard nextTime > sampleTime else { break }
            if nextTime >= followStart,
               let cursor = Self.interpolatedRawPosition(
                   at: min(nextTime, segment.outputRange.end.nextDown), in: segment.track.events) {
                if cursor.x < target.x - restAreaHalfSpan
                    || cursor.x > target.x + restAreaHalfSpan {
                    target.x = cursor.x
                }
                if cursor.y < target.y - restAreaHalfSpan
                    || cursor.y > target.y + restAreaHalfSpan {
                    target.y = cursor.y
                }
                target = target.constrained(to: ZoomViewportTransform.focusEdgeInset)
            }

            let deltaTime = max(nextTime - sampleTime, 0)
            let accelerationX = (
                stiffness * (target.x - position.x) - damping * velocityX
            ) / mass
            let accelerationY = (
                stiffness * (target.y - position.y) - damping * velocityY
            ) / mass
            velocityX += accelerationX * deltaTime
            velocityY += accelerationY * deltaTime
            position = NormalizedPoint(
                x: position.x + velocityX * deltaTime,
                y: position.y + velocityY * deltaTime
            ).constrained(to: ZoomViewportTransform.focusEdgeInset)
            sampleTime = nextTime
            result.append(AutomaticCameraFocusSample(time: sampleTime, focus: position))
        }
        return result
    }

    static func interpolatedRawPosition(
        at time: TimeInterval,
        in events: [PointerEventRecord]
    ) -> NormalizedPoint? {
        guard let first = events.first else { return nil }
        if time <= first.time { return first.location }
        guard let last = events.last, time < last.time else {
            return events.last?.location
        }
        var lower = events.startIndex
        var upper = events.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if events[middle].time <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let upperIndex = min(lower, events.index(before: events.endIndex))
        let lowerIndex = max(upperIndex - 1, events.startIndex)
        let a = events[lowerIndex]
        let b = events[upperIndex]
        let duration = max(b.time - a.time, .leastNonzeroMagnitude)
        let progress = min(max((time - a.time) / duration, 0), 1)
        return NormalizedPoint(
            x: a.location.x + (b.location.x - a.location.x) * progress,
            y: a.location.y + (b.location.y - a.location.y) * progress
        )
    }

    private func interpolatedAutomaticCameraFocus(
        at time: TimeInterval,
        samples: [AutomaticCameraFocusSample],
        fallback: NormalizedPoint
    ) -> NormalizedPoint {
        guard let first = samples.first else { return fallback }
        guard time > first.time else { return first.focus }
        guard let last = samples.last, time < last.time else { return samples.last?.focus ?? fallback }

        var lower = samples.startIndex
        var upper = samples.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if samples[middle].time <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let upperIndex = min(lower, samples.index(before: samples.endIndex))
        let lowerIndex = max(upperIndex - 1, samples.startIndex)
        let a = samples[lowerIndex]
        let b = samples[upperIndex]
        let duration = max(b.time - a.time, .leastNonzeroMagnitude)
        let progress = min(max((time - a.time) / duration, 0), 1)
        return NormalizedPoint(
            x: a.focus.x + (b.focus.x - a.focus.x) * progress,
            y: a.focus.y + (b.focus.y - a.focus.y) * progress
        )
    }

    private func cutBridgePosition(
        at time: TimeInterval,
        seamIndex: Int,
        motion: MotionStyle,
        style: CursorStyle
    ) -> NormalizedPoint? {
        guard seamIndex > segments.startIndex, seamIndex < segments.endIndex else { return nil }
        let previous = segments[seamIndex - 1]
        let next = segments[seamIndex]
        let cutTime = next.outputRange.start
        guard previous.sourceID == next.sourceID,
              abs(previous.outputRange.end - cutTime) <= Self.endpointEpsilon else { return nil }

        if time >= cutTime {
            guard time - cutTime < Self.maxCutBridgeDuration else { return nil }
        } else {
            guard cutTime - time < Self.maxCutBridgeDuration else { return nil }
            let postCap = seamIndex + 1 < segments.endIndex
                ? next.outputRange.duration * 0.55
                : next.outputRange.duration
            let availableAfterCut = min(
                next.firstClickTime.map { max($0 - cutTime, 0) } ?? postCap,
                postCap
            )
            guard availableAfterCut < Self.maxCutBridgeDuration else { return nil }
        }

        let previousEndTime = max(previous.outputRange.start, cutTime - Self.endpointEpsilon)
        guard let rawFrom = previous.track.evaluation(
            at: previousEndTime,
            motion: motion,
            style: style
        ).position,
        let rawNextStart = next.track.evaluation(
            at: cutTime,
            motion: motion,
            style: style
        ).position else { return nil }

        let jumpDistance = hypot(rawNextStart.x - rawFrom.x, rawNextStart.y - rawFrom.y)
        let distanceFactor = min(max((jumpDistance - 0.10) / 0.45, 0), 1)
        let targetDuration = Self.minCutBridgeDuration
            + (Self.maxCutBridgeDuration - Self.minCutBridgeDuration) * distanceFactor

        let postCap = seamIndex + 1 < segments.endIndex
            ? next.outputRange.duration * 0.55
            : next.outputRange.duration
        let availableUntilClick = next.firstClickTime.map { max($0 - cutTime, 0) }
        let postDuration = min(
            targetDuration,
            min(availableUntilClick ?? postCap, postCap)
        )

        let shortfall = max(targetDuration - postDuration, 0)
        let preDuration: TimeInterval
        if shortfall > Self.endpointEpsilon {
            let preCap = previous.outputRange.duration * 0.45
            let availableAfterLastClick = previous.lastClickTime.map {
                max(cutTime - ($0 + Self.preCutClickClearance), 0)
            } ?? preCap
            preDuration = min(shortfall, min(availableAfterLastClick, preCap))
        } else {
            preDuration = 0
        }

        let bridgeStart = cutTime - preDuration
        let bridgeEnd = cutTime + postDuration
        let totalDuration = bridgeEnd - bridgeStart
        guard totalDuration > Self.endpointEpsilon,
              time >= bridgeStart,
              time < bridgeEnd else { return nil }

        let fromTime = max(previous.outputRange.start, bridgeStart - Self.endpointEpsilon)
        let from: NormalizedPoint
        if preDuration > Self.endpointEpsilon {
            guard let prePosition = previous.track.evaluation(
                at: fromTime,
                motion: motion,
                style: style
            ).position else { return nil }
            from = prePosition
        } else {
            from = rawFrom
        }
        let toTime = min(next.outputRange.end - Self.endpointEpsilon, bridgeEnd)
        guard let to = next.track.evaluation(
            at: toTime,
            motion: motion,
            style: style
        ).position else { return nil }

        let chordX = to.x - from.x
        let chordY = to.y - from.y
        let chordLength = hypot(chordX, chordY)

        let incomingTangent = Self.clampedHermiteTangent(
            from: from,
            at: fromTime,
            referenceTime: max(previous.outputRange.start, fromTime - Self.bridgeVelocityStep),
            isIncoming: true,
            track: previous.track,
            motion: motion,
            style: style,
            bridgeDuration: totalDuration,
            chordX: chordX,
            chordY: chordY,
            chordLength: chordLength
        )

        let landsOnClick = availableUntilClick.map { postDuration >= $0 - Self.endpointEpsilon } ?? false
        let outgoingTangent: (x: Double, y: Double)
        if landsOnClick {
            outgoingTangent = (0, 0)
        } else {
            outgoingTangent = Self.clampedHermiteTangent(
                from: to,
                at: toTime,
                referenceTime: min(next.outputRange.end - Self.endpointEpsilon, toTime + Self.bridgeVelocityStep),
                isIncoming: false,
                track: next.track,
                motion: motion,
                style: style,
                bridgeDuration: totalDuration,
                chordX: chordX,
                chordY: chordY,
                chordLength: chordLength
            )
        }

        let u = min(max((time - bridgeStart) / totalDuration, 0), 1)
        let u2 = u * u
        let u3 = u2 * u
        let h00 = 2 * u3 - 3 * u2 + 1
        let h10 = u3 - 2 * u2 + u
        let h01 = -2 * u3 + 3 * u2
        let h11 = u3 - u2

        let x = min(max(h00 * from.x + h10 * incomingTangent.x + h01 * to.x + h11 * outgoingTangent.x, 0), 1)
        let y = min(max(h00 * from.y + h10 * incomingTangent.y + h01 * to.y + h11 * outgoingTangent.y, 0), 1)
        return NormalizedPoint(x: x, y: y)
    }

    private static func clampedHermiteTangent(
        from endpoint: NormalizedPoint,
        at endpointTime: TimeInterval,
        referenceTime: TimeInterval,
        isIncoming: Bool,
        track: PointerTrack,
        motion: MotionStyle,
        style: CursorStyle,
        bridgeDuration: TimeInterval,
        chordX: Double,
        chordY: Double,
        chordLength: Double
    ) -> (x: Double, y: Double) {
        let dt = abs(endpointTime - referenceTime)
        guard dt > endpointEpsilon,
              let reference = track.evaluation(
                  at: referenceTime,
                  motion: motion,
                  style: style
              ).position else {
            return (0, 0)
        }
        let vx = isIncoming ? (endpoint.x - reference.x) / dt : (reference.x - endpoint.x) / dt
        let vy = isIncoming ? (endpoint.y - reference.y) / dt : (reference.y - endpoint.y) / dt
        var tx = vx * bridgeDuration
        var ty = vy * bridgeDuration
        let length = hypot(tx, ty)
        guard length > 0.000_001 else { return (0, 0) }

        let alignment = chordLength > 0.000_1
            ? (tx * chordX + ty * chordY) / (length * chordLength)
            : 0
        let alignRatio = min(max((alignment + 1) * 0.5, 0), 1)
        let maxScale = 1.2 + 1.2 * alignRatio
        let maxTangent = min(max(chordLength * maxScale, 0.04), 0.72)
        if length > maxTangent {
            let factor = maxTangent / length
            tx *= factor
            ty *= factor
        }
        return (tx, ty)
    }

    func segmentIndex(at time: TimeInterval) -> Int? {
        guard time.isFinite, time >= 0 else { return nil }
        var lower = segments.startIndex
        var upper = segments.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if segments[middle].outputRange.end <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower < segments.endIndex else { return nil }
        let candidate = segments[lower]
        guard time >= candidate.outputRange.start else { return nil }
        return lower
    }
}

public extension RecorderProject {
    func trackingReference(for clip: ScreenMotionClip, at time: TimeInterval,
                           pointer: ProjectPointerTrack?) -> NormalizedPoint? {
        guard let pointer else { return nil }
        let sample = time >= clip.timing.startTime && time < clip.timing.effectEndTime
            ? time : clip.timing.startTime
        var motion = motion
        motion.lens = recordingLens(for: clip)
        let crop = screenCanvas(atOutputTime: sample, recordingSourceID: nil).crop
        var candidate = clip
        candidate.origin = .automatic
        let span = ScreenMotionTrack(timeline.screenMotionClips).trackingSpan(for: candidate, project: self)
        return pointer.automaticScreenFocus(at: sample, clip: span, motion: motion, crop: crop)
    }
}
