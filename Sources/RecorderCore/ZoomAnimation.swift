import Foundation

public struct NormalizedPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func constrained(to safeInset: Double) -> NormalizedPoint {
        let inset = min(max(safeInset, 0), 0.5)
        return NormalizedPoint(
            x: min(max(x, inset), 1 - inset),
            y: min(max(y, inset), 1 - inset)
        )
    }
}

public struct PointerClick: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var location: NormalizedPoint

    public init(time: TimeInterval, location: NormalizedPoint) {
        self.time = time
        self.location = location
    }
}

public enum PointerEventKind: String, Codable, Sendable {
    case move
    case leftClick
    case rightClick
}

public enum PointerModifier: String, Codable, CaseIterable, Sendable {
    case command
    case option
    case control
    case shift
    case capsLock
    case function
}

public enum KeyboardActivity: String, Codable, Sendable, CaseIterable {
    case typing, command, copy, cut, paste, undo, redo, selectAll, find, save

    public var shortcut: String? {
        switch self {
        case .typing: nil
        case .command: "⌘"
        case .copy: "⌘ C"
        case .cut: "⌘ X"
        case .paste: "⌘ V"
        case .undo: "⌘ Z"
        case .redo: "⇧ ⌘ Z"
        case .selectAll: "⌘ A"
        case .find: "⌘ F"
        case .save: "⌘ S"
        }
    }
}

public struct PointerEventRecord: Codable, Equatable, Sendable {
    public var time: TimeInterval
    public var location: NormalizedPoint
    public var kind: PointerEventKind
    public var modifiers: [PointerModifier]
    public var cursorAssetID: CursorAssetID?
    public var isDragging: Bool?
    public var keyboardActivity: KeyboardActivity?
    public var outsideCaptureClick = false

    public init(
        time: TimeInterval,
        location: NormalizedPoint,
        kind: PointerEventKind,
        modifiers: [PointerModifier] = [],
        cursorAssetID: CursorAssetID? = nil,
        isDragging: Bool? = nil,
        keyboardActivity: KeyboardActivity? = nil
    ) {
        self.time = time
        self.location = location
        self.kind = kind
        self.modifiers = modifiers
        self.cursorAssetID = cursorAssetID
        self.isDragging = isDragging
        self.keyboardActivity = keyboardActivity
    }

    private enum CodingKeys: String, CodingKey {
        case time, location, kind, modifiers, cursorAssetID, isDragging, keyboardActivity
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        time = try container.decode(TimeInterval.self, forKey: .time)
        location = try container.decode(NormalizedPoint.self, forKey: .location)
        kind = try container.decode(PointerEventKind.self, forKey: .kind)
        isDragging = try container.decodeIfPresent(Bool.self, forKey: .isDragging)
        keyboardActivity = try container.decodeIfPresent(KeyboardActivity.self, forKey: .keyboardActivity)
        modifiers = try container.decodeIfPresent([PointerModifier].self, forKey: .modifiers) ?? []
        cursorAssetID = try container.decodeIfPresent(
            CursorAssetID.self,
            forKey: .cursorAssetID
        )
    }
}

public enum ZoomKeyframeOrigin: String, Codable, Equatable, Sendable {
    case automatic
    case manual
}

public enum ZoomEasingPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case linear = "线性"
    case quadratic = "二次方缓动"
    case cubic = "三次方缓动"
    case quintic = "五次平滑"
    case spring = "弹簧"
    case custom = "自定义曲线"

    public var id: String { rawValue }

}

public struct ZoomBezierCurve: Codable, Equatable, Sendable {
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        self.x1 = min(max(x1, 0), 1)
        self.y1 = min(max(y1, 0), 1)
        self.x2 = min(max(x2, 0), 1)
        self.y2 = min(max(y2, 0), 1)
    }

    public static let linear = ZoomBezierCurve(x1: 0, y1: 0, x2: 1, y2: 1)
    public static let quadratic = ZoomBezierCurve(x1: 0.45, y1: 0, x2: 0.55, y2: 1)
    public static let cubic = ZoomBezierCurve(x1: 0.65, y1: 0, x2: 0.35, y2: 1)
    public static let quintic = ZoomBezierCurve(x1: 0.82, y1: 0, x2: 0.18, y2: 1)
    public static let slowPush = ZoomBezierCurve(x1: 0.28, y1: 0.08, x2: 0.72, y2: 0.92)

    public func point(at parameter: Double) -> NormalizedPoint {
        let t = min(max(parameter, 0), 1)
        let inverse = 1 - t
        let x = 3 * inverse * inverse * t * x1
            + 3 * inverse * t * t * x2
            + t * t * t
        let y = 3 * inverse * inverse * t * y1
            + 3 * inverse * t * t * y2
            + t * t * t
        return NormalizedPoint(x: x, y: y)
    }

    public func value(at normalizedTime: Double) -> Double {
        let targetX = min(max(normalizedTime, 0), 1)
        guard targetX > 0, targetX < 1 else { return targetX }
        var parameter = targetX

        for _ in 0..<7 {
            let point = point(at: parameter)
            let error = point.x - targetX
            if abs(error) < 0.000_01 { return point.y }
            let derivative = xDerivative(at: parameter)
            if abs(derivative) < 0.000_01 { break }
            let next = parameter - error / derivative
            if next < 0 || next > 1 { break }
            parameter = next
        }

        var lower = 0.0
        var upper = 1.0
        parameter = targetX
        for _ in 0..<18 {
            let point = point(at: parameter)
            if abs(point.x - targetX) < 0.000_01 { return point.y }
            if point.x < targetX {
                lower = parameter
            } else {
                upper = parameter
            }
            parameter = (lower + upper) / 2
        }
        return point(at: parameter).y
    }

    private func xDerivative(at parameter: Double) -> Double {
        let t = min(max(parameter, 0), 1)
        let inverse = 1 - t
        return 3 * inverse * inverse * x1
            + 6 * inverse * t * (x2 - x1)
            + 3 * t * t * (1 - x2)
    }
}

public enum ZoomTarget: String, Codable, CaseIterable, Sendable {
    case recording, overlayVideo
}

public enum MotionPaceMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case hold = "定格聚焦"
    case slowPush = "缓缓推进"

    public var id: String { rawValue }
}

public enum ZoomPaceMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case hold = "定格聚焦"
    case slowPush = "缓缓推进"
    case pullBack = "缓缓拉远"

    public var id: String { rawValue }
}

public struct ZoomAnimationClip: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var scale: Double
    public var focus: NormalizedPoint
    public var target: ZoomTarget
    public var origin: ZoomKeyframeOrigin
    public var paceMode: ZoomPaceMode
    public var movementGroupID: UUID?
    public var lensOverride: RecordingLens?
    public var textureOverride: LensTextureSettings?
    public var easing: ZoomEasingPreset
    public var customCurve: ZoomBezierCurve
    public var enterDuration: TimeInterval
    public var exitDuration: TimeInterval
    public var enterProgressOffset: Double
    public var exitProgressOffset: Double
    public var preferredEnterDuration: TimeInterval?
    public var preferredExitDuration: TimeInterval?
    public var transitionIntentVersion: Int

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        scale: Double = 1.6,
        focus: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5),
        origin: ZoomKeyframeOrigin = .manual,
        paceMode: ZoomPaceMode = .hold,
        easing: ZoomEasingPreset = .cubic,
        customCurve: ZoomBezierCurve = .cubic,
        enterDuration: TimeInterval = 0.7,
        exitDuration: TimeInterval = 0.7,
        enterProgressOffset: Double = 0,
        exitProgressOffset: Double = 0,
        preferredEnterDuration: TimeInterval? = nil,
        preferredExitDuration: TimeInterval? = nil,
        transitionIntentVersion: Int = 1,
        target: ZoomTarget = .recording
    ) {
        self.id = id
        self.startTime = max(startTime, 0)
        self.endTime = max(endTime, self.startTime)
        self.scale = max(scale, 1)
        self.focus = focus.constrained(to: ZoomViewportTransform.focusEdgeInset)
        self.origin = target == .overlayVideo ? .manual : origin
        self.paceMode = paceMode
        self.easing = easing
        self.customCurve = customCurve
        self.enterDuration = min(max(enterDuration, 0), 5)
        self.exitDuration = min(max(exitDuration, 0), 5)
        self.enterProgressOffset = min(max(enterProgressOffset, 0), 1)
        self.exitProgressOffset = min(max(exitProgressOffset, 0), 1)
        self.preferredEnterDuration = preferredEnterDuration
        self.preferredExitDuration = preferredExitDuration
        self.transitionIntentVersion = transitionIntentVersion
        self.target = target
    }

    public var duration: TimeInterval {
        max(endTime - startTime, 0)
    }

    public var effectEndTime: TimeInterval {
        paceMode == .pullBack ? endTime : endTime + exitDuration
    }

    public var pullBackLead: TimeInterval {
        startTime <= 0.000_001 ? 0 : min(0.45, duration / 6)
    }

    public mutating func changePace(to value: ZoomPaceMode) {
        guard value != paceMode else { return }
        paceMode = value
        movementGroupID = nil
        enterProgressOffset = 0
        exitProgressOffset = 0
    }

    private enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, scale, focus, origin, paceMode, movementGroupID, easing
        case customCurve, enterDuration, exitDuration
        case enterProgressOffset, exitProgressOffset
        case preferredEnterDuration, preferredExitDuration
        case transitionIntentVersion, target, textureOverride, lensOverride
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            startTime: try container.decode(TimeInterval.self, forKey: .startTime),
            endTime: try container.decode(TimeInterval.self, forKey: .endTime),
            scale: try container.decodeIfPresent(Double.self, forKey: .scale) ?? 1.6,
            focus: try container.decodeIfPresent(NormalizedPoint.self, forKey: .focus)
                ?? NormalizedPoint(x: 0.5, y: 0.5),
            origin: try container.decodeIfPresent(ZoomKeyframeOrigin.self, forKey: .origin) ?? .manual,
            paceMode: try container.decodeIfPresent(ZoomPaceMode.self, forKey: .paceMode) ?? .hold,
            easing: try container.decodeIfPresent(ZoomEasingPreset.self, forKey: .easing) ?? .cubic,
            customCurve: try container.decodeIfPresent(ZoomBezierCurve.self, forKey: .customCurve) ?? .cubic,
            enterDuration: try container.decodeIfPresent(TimeInterval.self, forKey: .enterDuration) ?? 0.55,
            exitDuration: try container.decodeIfPresent(TimeInterval.self, forKey: .exitDuration) ?? 0.55,
            enterProgressOffset: try container.decodeIfPresent(Double.self, forKey: .enterProgressOffset) ?? 0,
            exitProgressOffset: try container.decodeIfPresent(Double.self, forKey: .exitProgressOffset) ?? 0,
            preferredEnterDuration: try container.decodeIfPresent(TimeInterval.self, forKey: .preferredEnterDuration),
            preferredExitDuration: try container.decodeIfPresent(TimeInterval.self, forKey: .preferredExitDuration),
            transitionIntentVersion: try container.decodeIfPresent(Int.self, forKey: .transitionIntentVersion) ?? 0,
            target: try container.decodeIfPresent(ZoomTarget.self, forKey: .target) ?? .recording
        )
        lensOverride = try container.decodeIfPresent(RecordingLens.self, forKey: .lensOverride)
        textureOverride = try container.decodeIfPresent(LensTextureSettings.self, forKey: .textureOverride)
        movementGroupID = try container.decodeIfPresent(UUID.self, forKey: .movementGroupID)
    }
}

public struct ManualZoomViewportTransition: Equatable, Sendable {
    public var fromScale: Double
    public var fromFocus: NormalizedPoint
    public var toScale: Double
    public var toFocus: NormalizedPoint
    public var progress: Double
    var fromTracked = false
    var toTracked = false
    var matchedRegion: NormalizedCrop?
}

public struct ZoomSample: Equatable, Sendable {
    public var scale: Double
    public var focus: NormalizedPoint
    public var framingProgress: Double
    public var manualViewportTransition: ManualZoomViewportTransition?
    var trackingScale: Double?

    public init(
        scale: Double,
        focus: NormalizedPoint,
        framingProgress: Double? = nil,
        manualViewportTransition: ManualZoomViewportTransition? = nil
    ) {
        self.scale = scale
        self.focus = focus
        self.framingProgress = min(
            max(framingProgress ?? (scale > 1.0001 ? 1 : 0), 0),
            1
        )
        self.manualViewportTransition = manualViewportTransition
    }
}

public struct ZoomViewportTransform: Equatable, Sendable {
    public static let focusEdgeInset = 0.0

    public static let compositionGuideInset = 0.12

    public static let framingTargetInset = 0.30

    public var scale: Double
    public var translation: NormalizedPoint

    public init(scale: Double, translation: NormalizedPoint) {
        self.scale = scale
        self.translation = translation
    }

    public static func make(
        from sample: ZoomSample,
        crop: NormalizedCrop = .full,
        covering visibleRect: CompositionRect? = nil
    ) -> ZoomViewportTransform {
        if let transition = sample.manualViewportTransition {
            var fromSample = ZoomSample(scale: transition.fromScale,
                focus: transition.fromFocus, framingProgress: 1)
            if transition.fromTracked { fromSample.trackingScale = transition.fromScale }
            var from = make(from: fromSample, crop: crop, covering: visibleRect)
            if let box = transition.matchedRegion {
                from.scale /= box.width
                from.translation.x += (0.5 - box.x - box.width / 2) * from.scale
                from.translation.y += (0.5 - box.y - box.height / 2) * from.scale
            }
            var toSample = ZoomSample(scale: transition.toScale,
                focus: transition.toFocus, framingProgress: 1)
            if transition.toTracked { toSample.trackingScale = transition.toScale }
            let to = make(from: toSample, crop: crop, covering: visibleRect)
            let progress = min(max(transition.progress, 0), 1)
            return ZoomViewportTransform(
                scale: from.scale + (to.scale - from.scale) * progress,
                translation: NormalizedPoint(
                    x: from.translation.x + (to.translation.x - from.translation.x) * progress,
                    y: from.translation.y + (to.translation.y - from.translation.y) * progress
                )
            )
        }
        let scale = min(max(sample.scale, 1), 6)
        let safeCrop = crop.clamped()
        let localFocus = NormalizedPoint(
            x: min(max((sample.focus.x - safeCrop.x) / safeCrop.width, 0), 1),
            y: min(max((sample.focus.y - safeCrop.y) / safeCrop.height, 0), 1)
        ).constrained(to: focusEdgeInset)
        let destination = localFocus.constrained(to: framingTargetInset)
        let progress = min(max(sample.framingProgress, 0), 1)
        let desiredPoint = NormalizedPoint(
            x: localFocus.x + (destination.x - localFocus.x) * progress,
            y: localFocus.y + (destination.y - localFocus.y) * progress
        )
        let scaledPoint = NormalizedPoint(
            x: 0.5 + scale * (localFocus.x - 0.5),
            y: 0.5 + scale * (localFocus.y - 0.5)
        )

        var translation = NormalizedPoint(
            x: desiredPoint.x - scaledPoint.x,
            y: desiredPoint.y - scaledPoint.y
        )
        if let reference = sample.trackingScale, reference > 1.0001 {
            let center = localFocus.constrained(to: 0.5 / reference)
            let weight = reference * (scale - 1) / (reference - 1)
            translation = NormalizedPoint(x: (0.5 - center.x) * weight, y: (0.5 - center.y) * weight)
        }
        if let visibleRect {
            translation = NormalizedPoint(
                x: min(
                    max(translation.x, visibleRect.x + visibleRect.width - 0.5 - scale / 2),
                    visibleRect.x - 0.5 + scale / 2
                ),
                y: min(
                    max(translation.y, visibleRect.y + visibleRect.height - 0.5 - scale / 2),
                    visibleRect.y - 0.5 + scale / 2
                )
            )
        }
        return ZoomViewportTransform(scale: scale, translation: translation)
    }
}

public struct ZoomAnimationTrack: Equatable, Sendable {
    public let animations: [ZoomAnimationClip]
    public let outputDuration: TimeInterval?
    private let authoredAnimations: [ZoomAnimationClip]
    private let targetTracks: [ZoomTarget: ZoomAnimationTrack]
    private static let empty = ZoomAnimationTrack([])

    public func forTarget(_ target: ZoomTarget) -> Self {
        if let track = targetTracks[target] { return track }
        return authoredAnimations.first?.target == target ? self : Self.empty
    }

    func recordingPlayback(at time: Double, boundary: RecordingSegmentBoundary,
                           project: RecorderProject, spatial: ScreenMotionTrack)
        -> (track: Self, returning: RecordingZoomReturn?) {
        guard !project.additionalSources.isEmpty, boundary.start > 0,
              let clip = activeClip(at: time), boundary.isAtOrAfter(clip.endTime) else { return (self, nil) }
        var edge = boundary
        var cuts: [RecordingZoomReturn.Cut] = []
        while edge.start > 0, edge.isAtOrAfter(clip.endTime) {
            if edge.changesRecording, let previous = edge.previous, let next = edge.segment {
                if spatial.junction(at: time, zooms: self)?.entering3D == true { return (self, nil) }
                guard clip.exitDuration > 0.001, clip.paceMode != .pullBack,
                      spatial.activeClip(at: time) == nil,
                      project.source(previous.resolvedSourceID)?.capture.source != .cameraOnly,
                      project.source(next.resolvedSourceID)?.capture.source != .cameraOnly
                else { return (Self.empty, nil) }
                cuts.append(.init(start: edge.start, previous: previous))
            }
            let prior = project.timeline.recordingSegmentBoundary(
                atOutputTime: edge.start - TimelineMediaPlan.boundaryProbeOffset)
            guard prior.start < edge.start else { break }
            edge = prior
        }
        guard let first = cuts.popLast() else { return (self, nil) }
        return (self, RecordingZoomReturn(first: first, laterCuts: cuts))
    }

    private struct JoinedMove: Equatable, Sendable {
        let first: Int
        let clip: ZoomAnimationClip
    }
    private let joined: [Int: JoinedMove]

    private static func joinedMoves(in clips: [ZoomAnimationClip]) -> [Int: JoinedMove] {
        var result: [Int: JoinedMove] = [:]
        var index = 0
        while index < clips.count {
            let first = index
            let origin = clips[first]
            index += 1
            guard let id = origin.movementGroupID, origin.paceMode != .hold else { continue }
            while index < clips.count {
                let next = clips[index]
                guard next.movementGroupID == id, next.paceMode == origin.paceMode,
                      next.origin == origin.origin, next.target == origin.target,
                      next.scale == origin.scale, next.focus == origin.focus,
                      abs(next.startTime - clips[index - 1].endTime) < 0.000_001 else { break }
                index += 1
            }
            guard index > first + 1 else { continue }
            let last = clips[index - 1]
            var whole = origin
            whole.endTime = last.endTime
            whole.exitDuration = last.exitDuration
            whole.exitProgressOffset = last.exitProgressOffset
            let move = JoinedMove(first: first, clip: whole)
            for member in first..<index { result[member] = move }
        }
        return result
    }

    private let animationIndicesByID: [UUID: Int]
    private let prefixMaximumEffectEnd: [TimeInterval]

    public init(_ authoredAnimations: [ZoomAnimationClip], outputDuration: TimeInterval? = nil) {
        self.authoredAnimations = authoredAnimations
        self.outputDuration = outputDuration
        let tracks: [ZoomTarget: ZoomAnimationTrack]
        if let first = authoredAnimations.first, authoredAnimations.contains(where: { $0.target != first.target }) {
            tracks = Dictionary(grouping: authoredAnimations, by: \.target).mapValues {
                ZoomAnimationTrack($0, outputDuration: outputDuration)
            }
        } else {
            tracks = [:]
        }
        targetTracks = tracks
        let animations: [ZoomAnimationClip]
        if !tracks.isEmpty {
            animations = ZoomTarget.allCases.flatMap { tracks[$0]?.animations ?? [] }
        } else if let outputDuration {
            animations = ZoomTransitionResolution.resolve(authoredAnimations, outputDuration: outputDuration)
        } else {
            animations = authoredAnimations
        }
        if TimelineTrackOrdering.zoomAnimationsNeedRepair(animations) {
            self.animations = animations
                .filter { $0.duration > 0.001 }
                .sorted { lhs, rhs in
                    lhs.startTime == rhs.startTime
                        ? lhs.id.uuidString < rhs.id.uuidString
                        : lhs.startTime < rhs.startTime
                }
        } else {
            self.animations = animations
        }
        var indicesByID: [UUID: Int] = [:]
        for (index, animation) in self.animations.enumerated()
        where indicesByID[animation.id] == nil {
            indicesByID[animation.id] = index
        }
        animationIndicesByID = indicesByID
        joined = Self.joinedMoves(in: self.animations)
        var maximumEffectEnd = -TimeInterval.infinity
        prefixMaximumEffectEnd = self.animations.map { animation in
            maximumEffectEnd = max(maximumEffectEnd, animation.effectEndTime)
            return maximumEffectEnd
        }
    }

    public func bounded(to duration: TimeInterval?) -> ZoomAnimationTrack {
        guard let duration, duration != outputDuration else { return self }
        return ZoomAnimationTrack(authoredAnimations, outputDuration: duration)
    }

    public func sample(
        at time: TimeInterval,
        motion: MotionStyle = MotionStyle(),
        automaticFocus: NormalizedPoint? = nil,
        inheritedAutomaticFocus: NormalizedPoint? = nil,
        reanchorAutomaticEntry: Bool = false,
        matchedRegion: NormalizedCrop? = nil
    ) -> ZoomSample {
        let index = activeClipIndex(at: time)
        let move = index.flatMap { joined[$0] }
        return ZoomInterpolator.sample(
            orderedAnimations: animations,
            activeClipIndex: move?.first ?? index,
            joinedMove: move?.clip,
            at: time,
            motion: motion,
            automaticFocus: automaticFocus,
            inheritedAutomaticFocus: inheritedAutomaticFocus,
            reanchorAutomaticEntry: reanchorAutomaticEntry,
            matchedRegion: matchedRegion
        )
    }

    func authoredShots(at time: TimeInterval) -> (current: ZoomAnimationClip, previous: ZoomAnimationClip?)? {
        guard let i = lastStartedClipIndex(at: time) else { return nil }
        return (animations[i], i > 0 ? animations[i - 1] : nil)
    }

    public func activeClip(at time: TimeInterval) -> ZoomAnimationClip? {
        activeClipIndex(at: time).map { joined[$0]?.clip ?? animations[$0] }
    }

    public func adjacentPreviousClip(to clip: ZoomAnimationClip) -> ZoomAnimationClip? {
        guard let member = animationIndicesByID[clip.id] else { return nil }
        let index = joined[member]?.first ?? member
        guard index > animations.startIndex else { return nil }
        let previous = joined[index - 1]?.clip ?? animations[index - 1]
        guard previous.paceMode != .pullBack, abs(previous.endTime - animations[index].startTime)
                <= ZoomInterpolator.adjacencyTolerance else { return nil }
        return previous
    }

    private func lastStartedClipIndex(at time: TimeInterval) -> Int? {
        guard time.isFinite, !animations.isEmpty else { return nil }
        var lower = animations.startIndex
        var upper = animations.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if animations[middle].startTime <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower > animations.startIndex ? lower - 1 : nil
    }

    private func activeClipIndex(at time: TimeInterval) -> Int? {
        guard var index = lastStartedClipIndex(at: time) else { return nil }
        while true {
            let clip = animations[index]
            if time >= clip.startTime, time <= clip.effectEndTime {
                return index
            }
            guard index > animations.startIndex,
                  prefixMaximumEffectEnd[index - 1] >= time else { return nil }
            index -= 1
        }
    }
}

public enum ZoomInterpolator {
    public static let adjacencyTolerance: TimeInterval = 1.0 / 120.0

    private static let trackCache = ZoomTrackCacheStore()

    public static func sample(
        animations: [ZoomAnimationClip],
        at time: TimeInterval,
        motion: MotionStyle = MotionStyle(),
        automaticFocus: NormalizedPoint? = nil,
        inheritedAutomaticFocus: NormalizedPoint? = nil,
        reanchorAutomaticEntry: Bool = false
    ) -> ZoomSample {
        trackCache.track(for: animations).forTarget(.recording).sample(
            at: time,
            motion: motion,
            automaticFocus: automaticFocus,
            inheritedAutomaticFocus: inheritedAutomaticFocus,
            reanchorAutomaticEntry: reanchorAutomaticEntry
        )
    }

    static func sample(
        orderedAnimations: [ZoomAnimationClip],
        activeClipIndex: Int?,
        joinedMove: ZoomAnimationClip?,
        at time: TimeInterval,
        motion: MotionStyle,
        automaticFocus: NormalizedPoint?,
        inheritedAutomaticFocus: NormalizedPoint?,
        reanchorAutomaticEntry: Bool,
        matchedRegion: NormalizedCrop? = nil
    ) -> ZoomSample {
        let center = NormalizedPoint(x: 0.5, y: 0.5)
        let ordered = orderedAnimations
        guard let clipIndex = activeClipIndex,
              ordered.indices.contains(clipIndex) else {
            return ZoomSample(scale: 1, focus: center, framingProgress: 0)
        }
        let active = joinedMove ?? ordered[clipIndex]
        let clip = motion.lens.mode == .continuous ? active.withContinuousEasing : active
        let targetFocus = automaticTargetFocus(for: clip, automaticFocus: automaticFocus)

        let previous = clipIndex > ordered.startIndex ? ordered[clipIndex - 1] : nil
        let adjacentPrevious = previous.flatMap { candidate in
            candidate.paceMode != .pullBack && abs(candidate.endTime - clip.startTime) <= Self.adjacencyTolerance
                ? candidate
                : nil
        }
        let inheritedStart = adjacentPrevious.map { previousClip in
            ZoomSample(
                scale: previousClip.scale,
                focus: automaticTargetFocus(
                    for: previousClip,
                    automaticFocus: inheritedAutomaticFocus
                ),
                framingProgress: 1
            )
        }

        let zoomProgress: Double
        if clip.paceMode == .pullBack {
            let lead = clip.pullBackLead
            let offset = reanchorAutomaticEntry ? 0 : clip.enterProgressOffset
            let elapsed = offset * clip.duration + (1 - offset) * max(0, time - clip.startTime)
            if elapsed >= lead {
                let phase = min(max((elapsed - lead) / max(clip.duration - lead, 0.000_001), 0), 1)
                let strength = 1 - ZoomBezierCurve.slowPush.value(at: phase)
                return ZoomSample(
                    scale: interpolate(1, clip.scale, strength),
                    focus: targetFocus,
                    framingProgress: strength
                )
            }
            zoomProgress = ZoomBezierCurve.slowPush.value(at: elapsed / lead)
        } else if clip.paceMode == .slowPush, clip.duration > 0.001, time < clip.endTime {
            let local = min(max((time - clip.startTime) / clip.duration, 0), 1)
            let offset = reanchorAutomaticEntry ? 0 : clip.enterProgressOffset
            let linear = offset + (1 - offset) * local
            zoomProgress = ZoomBezierCurve.slowPush.value(at: linear)
        } else {
            let effectiveEnterDuration = inheritedStart != nil && clip.paceMode == .hold
                ? clip.handoffDuration(motion: motion) : min(clip.enterDuration, clip.duration)
            if effectiveEnterDuration > 0.001, time < clip.startTime + effectiveEnterDuration {
                let local = (time - clip.startTime) / effectiveEnterDuration
                let offset = reanchorAutomaticEntry ? 0 : clip.enterProgressOffset
                let linear = offset + (1 - offset) * local
                zoomProgress = easedProgress(
                    linear,
                    preset: clip.easing,
                    customCurve: clip.customCurve,
                    motion: motion
                )
            } else if time <= clip.endTime {
                zoomProgress = 1
            } else if clip.exitDuration > 0.001 {
                let local = (time - clip.endTime) / clip.exitDuration
                let linear = clip.exitProgressOffset
                    + (1 - clip.exitProgressOffset) * local
                zoomProgress = 1 - easedProgress(
                    linear,
                    preset: clip.easing,
                    customCurve: clip.customCurve,
                    motion: motion
                )
            } else {
                zoomProgress = 0
            }
        }
        if let inheritedStart, time <= clip.endTime {
            let fromTracked = motion.lens.mode != .classic && adjacentPrevious?.usesRecordingLens == true
            let toTracked = motion.lens.mode != .classic && clip.usesRecordingLens
            let matchedRegion = matchedRegion.flatMap { $0.canFrameRecording(at: inheritedStart.scale) ? $0 : nil }
            let manualTransition: ManualZoomViewportTransition? =
                (clip.origin == .manual || fromTracked || toTracked || matchedRegion != nil)
                ? ManualZoomViewportTransition(
                    fromScale: inheritedStart.scale, fromFocus: inheritedStart.focus,
                    toScale: clip.scale, toFocus: targetFocus, progress: zoomProgress,
                    fromTracked: fromTracked, toTracked: toTracked, matchedRegion: matchedRegion
                ) : nil
            let entryFocus = matchedRegion.map { region in
                NormalizedPoint(x: region.x + inheritedStart.focus.x * region.width,
                                y: region.y + inheritedStart.focus.y * region.height)
            } ?? inheritedStart.focus
            return ZoomSample(
                scale: interpolate(inheritedStart.scale, clip.scale, zoomProgress),
                focus: NormalizedPoint(
                    x: interpolate(entryFocus.x, targetFocus.x, zoomProgress),
                    y: interpolate(entryFocus.y, targetFocus.y, zoomProgress)
                ),
                framingProgress: 1,
                manualViewportTransition: manualTransition
            )
        }
        var sample = ZoomSample(
            scale: interpolate(1, clip.scale, zoomProgress),
            focus: targetFocus,
            framingProgress: zoomProgress
        )
        if motion.lens.mode != .classic && clip.usesRecordingLens { sample.trackingScale = clip.scale }
        return sample
    }

    public static func automaticTargetFocus(
        for clip: ZoomAnimationClip,
        automaticFocus: NormalizedPoint?
    ) -> NormalizedPoint {
        let base = clip.focus.constrained(to: ZoomViewportTransform.focusEdgeInset)
        guard clip.origin == .automatic, let automaticFocus else { return base }
        return automaticFocus.constrained(to: ZoomViewportTransform.focusEdgeInset)
    }

    public static func easedProgress(
        _ value: Double,
        preset: ZoomEasingPreset,
        customCurve: ZoomBezierCurve = .cubic,
        motion: MotionStyle = MotionStyle()
    ) -> Double {
        let t = min(max(value, 0), 1)
        switch preset {
        case .linear:
            return ZoomBezierCurve.linear.value(at: t)
        case .quadratic:
            return ZoomBezierCurve.quadratic.value(at: t)
        case .cubic:
            return ZoomBezierCurve.cubic.value(at: t)
        case .quintic:
            return ZoomBezierCurve.quintic.value(at: t)
        case .spring:
            return springProgress(
                t,
                mass: motion.screenSpringMass,
                stiffness: motion.screenSpringStiffness,
                damping: motion.screenSpringDamping
            )
        case .custom:
            return customCurve.value(at: t)
        }
    }

    private static func interpolate(_ from: Double, _ to: Double, _ progress: Double) -> Double {
        from + (to - from) * progress
    }

    static func springProgress(
        _ value: Double,
        mass: Double,
        stiffness: Double,
        damping: Double
    ) -> Double {
        let t = min(max(value, 0), 1)
        guard t > 0, t < 1 else { return t }
        let safeMass = max(mass, 0.01)
        let safeStiffness = max(stiffness, 0.01)
        let safeDamping = max(damping, 0.01)
        let omega0 = sqrt(safeStiffness / safeMass)
        let zeta = min(safeDamping / (2 * sqrt(safeStiffness * safeMass)), 0.9999)
        let omegaD = omega0 * sqrt(max(1 - zeta * zeta, .leastNonzeroMagnitude))
        let duration = 0.72

        func response(at seconds: Double) -> Double {
            let envelope = exp(-zeta * omega0 * seconds)
            let oscillation = cos(omegaD * seconds)
                + (zeta * omega0 / omegaD) * sin(omegaD * seconds)
            return 1 - envelope * oscillation
        }

        return min(max(response(at: t * duration) / response(at: duration), 0), 1)
    }
}

private final class ZoomTrackCacheStore: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(key: [ZoomAnimationClip], track: ZoomAnimationTrack)] = []

    func track(for animations: [ZoomAnimationClip]) -> ZoomAnimationTrack {
        lock.lock()
        defer { lock.unlock() }
        if let entry = entries.first(where: { $0.key == animations }) {
            return entry.track
        }
        let track = ZoomAnimationTrack(animations)
        entries.insert((animations, track), at: 0)
        if entries.count > 4 { entries.removeLast() }
        return track
    }
}
