import Foundation

/// Time-varying presentation of the recorded screen card. Crop, frame chrome,
/// border and shadow remain base appearance; this state owns spatial motion.
public struct ScreenMotionState: Codable, Equatable, Sendable {
    public var position: NormalizedPoint
    public var scale: Double
    public var rotationX: Double
    public var rotationY: Double
    public var rotationZ: Double
    public var perspective: Double

    public init(
        position: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5),
        scale: Double = 1,
        rotationX: Double = 0,
        rotationY: Double = 0,
        rotationZ: Double = 0,
        perspective: Double = 0.65
    ) {
        self.position = position
        self.scale = scale
        self.rotationX = rotationX
        self.rotationY = rotationY
        self.rotationZ = rotationZ
        self.perspective = perspective
    }
}

public struct ScreenMotionClip: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var timing: TransitionTiming
    public var target: ScreenMotionState
    /// 组合布局预设插入的跨轨道配对 ID；拖动/缩放一侧时另一侧跟随。
    public var groupID: UUID?
    /// `.automatic` tracks the recorded pointer (matching Zoom's auto-follow);
    /// `.manual` keeps the authored `target.position` anchor.
    public var origin: ZoomKeyframeOrigin
    /// Optional subtle 3D parallax tilt driven by the live auto-followed focus.
    public var dynamicTilt: Bool
    /// `.hold` transitions over `leadInDuration` then holds; `.slowPush` glides
    /// continuously from the inherited start toward `target` across the entire
    /// clip duration with gentle ease-in-out.
    public var paceMode: MotionPaceMode

    public init(
        id: UUID = UUID(),
        timing: TransitionTiming,
        target: ScreenMotionState,
        groupID: UUID? = nil,
        origin: ZoomKeyframeOrigin = .manual,
        dynamicTilt: Bool = false,
        paceMode: MotionPaceMode = .hold
    ) {
        self.id = id
        self.timing = timing
        self.target = target
        self.groupID = groupID
        self.origin = origin
        self.dynamicTilt = dynamicTilt
        self.paceMode = paceMode
    }

    private enum CodingKeys: String, CodingKey {
        case id, timing, target, groupID, origin, dynamicTilt, paceMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timing = try container.decode(TransitionTiming.self, forKey: .timing)
        target = try container.decode(ScreenMotionState.self, forKey: .target)
        groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
        origin = try container.decodeIfPresent(ZoomKeyframeOrigin.self, forKey: .origin) ?? .manual
        dynamicTilt = try container.decodeIfPresent(Bool.self, forKey: .dynamicTilt) ?? false
        paceMode = try container.decodeIfPresent(MotionPaceMode.self, forKey: .paceMode) ?? .hold
    }

    /// Proxy zoom clip over this 3D clip's time range so `ProjectPointerTrack`
    /// can drive smooth, dead-zone-stabilized pointer following identically to
    /// automatic zoom clips across both preview and export.
    public func automaticFocusProxyClip() -> ZoomAnimationClip {
        ZoomAnimationClip(
            id: id,
            startTime: timing.startTime,
            endTime: timing.startTime + max(timing.duration, 0.01),
            scale: max(target.scale, 1.35),
            focus: target.position,
            origin: .automatic,
            paceMode: paceMode == .slowPush ? .slowPush : .hold,
            easing: timing.easing,
            customCurve: timing.customCurve,
            enterDuration: paceMode == .slowPush ? timing.duration : timing.leadInDuration,
            exitDuration: timing.returnDuration,
            enterProgressOffset: timing.leadInProgressOffset,
            exitProgressOffset: timing.returnProgressOffset
        )
    }

    /// Subtle parallax tilt offset around the authored base posture when
    /// `origin == .automatic && dynamicTilt`. Kept intentionally restrained
    /// (`±6°` pitch, `±8°` yaw) so screen text stays crisp and comfortable.
    public static func dynamicTiltDelta(
        for focus: NormalizedPoint
    ) -> (rotationX: Double, rotationY: Double) {
        let clampedX = min(max(focus.x.isFinite ? focus.x : 0.5, 0), 1)
        let clampedY = min(max(focus.y.isFinite ? focus.y : 0.5, 0), 1)
        let dx = clampedX - 0.5
        let dy = clampedY - 0.5
        return (rotationX: dy * 12, rotationY: -dx * 16)
    }

    public func resolvedTarget(automaticFocus: NormalizedPoint?) -> ScreenMotionState {
        guard origin == .automatic else { return target }
        let focus = automaticFocus ?? target.position
        let clampedFocus = NormalizedPoint(
            x: min(max(focus.x.isFinite ? focus.x : 0.5, 0), 1),
            y: min(max(focus.y.isFinite ? focus.y : 0.5, 0), 1)
        )
        var state = target
        state.position = clampedFocus
        if dynamicTilt {
            let delta = Self.dynamicTiltDelta(for: clampedFocus)
            state.rotationX = min(max(state.rotationX + delta.rotationX, -35), 35)
            state.rotationY = min(max(state.rotationY + delta.rotationY, -45), 45)
        }
        return state
    }
}

/// 锚点空间：rect 线性过渡需要的画布与适配尺寸。
/// 提供后，位置/大小按“内容的几分之几对齐画布的几分之几”在 rect 空间线性
/// 插值（缩放锚点从动画开始就钉在目标区域），而不是分别独立插值
/// （pos×(W−scaledW) 的双线性路径会先居中放大、后漂移）。
public struct ScreenAnchorViewport: Equatable, Sendable {
    public var canvasWidth: Double
    public var canvasHeight: Double
    public var fittedWidth: Double
    public var fittedHeight: Double
    /// Outer border at screen-motion scale 1. The border scales with the card,
    /// so it participates in the same direct pixel-offset interpolation.
    public var borderWidthAtScaleOne: Double
    /// Decoration expansion beyond the recorded content at motion scale 1.
    /// Window/browser chrome currently expands upward, but all four values are
    /// explicit so positioning never assumes a symmetric card again.
    public var decorationTopAtScaleOne: Double
    public var decorationRightAtScaleOne: Double
    public var decorationBottomAtScaleOne: Double
    public var decorationLeftAtScaleOne: Double

    public init(
        canvasWidth: Double,
        canvasHeight: Double,
        fittedWidth: Double,
        fittedHeight: Double,
        borderWidthAtScaleOne: Double = 0,
        decorationTopAtScaleOne: Double = 0,
        decorationRightAtScaleOne: Double = 0,
        decorationBottomAtScaleOne: Double = 0,
        decorationLeftAtScaleOne: Double = 0
    ) {
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.fittedWidth = fittedWidth
        self.fittedHeight = fittedHeight
        self.borderWidthAtScaleOne = borderWidthAtScaleOne
        self.decorationTopAtScaleOne = decorationTopAtScaleOne
        self.decorationRightAtScaleOne = decorationRightAtScaleOne
        self.decorationBottomAtScaleOne = decorationBottomAtScaleOne
        self.decorationLeftAtScaleOne = decorationLeftAtScaleOne
    }
}

/// Evaluated screen motion plus a non-singular pixel-space translation.
/// `ScreenMotionState.position` remains the persisted editing representation;
/// render geometry consumes `manualOffset` when an anchor viewport is known.
public struct ScreenMotionSample: Equatable, Sendable {
    public var state: ScreenMotionState
    public var manualOffset: CompositionPoint?
    /// The semantic point that must remain fixed while the decorated card is
    /// tilted or rotated. It interpolates independently from the temporary
    /// normalized position reconstructed for legacy 2D layout.
    public var projectionAnchor: NormalizedPoint

    public init(
        state: ScreenMotionState,
        manualOffset: CompositionPoint?,
        projectionAnchor: NormalizedPoint? = nil
    ) {
        self.state = state
        self.manualOffset = manualOffset
        self.projectionAnchor = projectionAnchor ?? state.position
    }
}

private enum ScreenMotionFraming {
    /// The project's ordinary screen placement. Edge values keep the complete
    /// decorated card inside the canvas whenever its size permits.
    case placement
    /// A 3D target is a point of interest inside the recorded screen. As the
    /// target grows, that authored point moves into a central safe area while
    /// remaining the real projection pivot.
    case focus
}

/// Immutable, pre-sorted screen motion evaluator. A clip starts from the last
/// completed target and reaches its target exactly at `endTime`. 片段不再与
/// 后一段相接且带回落时长时，先平滑回到基础状态再继续；相接的片段永远直接
/// 串联（关键帧效果），过渡全部走非线性缓动。
public struct ScreenMotionTrack: Equatable, Sendable {
    public let clips: [ScreenMotionClip]
    private let usesIndexedEvaluation: Bool

    public init(_ clips: [ScreenMotionClip]) {
        if TimelineTrackOrdering.screenMotionClipsNeedRepair(clips) {
            self.clips = clips.sorted { lhs, rhs in
                lhs.timing.startTime == rhs.timing.startTime
                    ? lhs.id.uuidString < rhs.id.uuidString
                    : lhs.timing.startTime < rhs.timing.startTime
            }
        } else {
            self.clips = clips
        }
        let timingsAreValid = self.clips.allSatisfy {
            $0.timing.startTime.isFinite
                && $0.timing.duration.isFinite
                && $0.timing.duration > 0
        }
        let sequenceIsNonoverlapping = zip(self.clips, self.clips.dropFirst()).allSatisfy {
            previous, next in
            let gap = next.timing.startTime - previous.timing.endTime
            let touches = gap <= ZoomInterpolator.adjacencyTolerance
            let clears = next.timing.startTime >= previous.timing.effectEndTime - 0.000_1
            return next.timing.startTime >= previous.timing.endTime - 0.000_1
                && (touches || clears)
        }
        usesIndexedEvaluation = timingsAreValid && sequenceIsNonoverlapping
    }

    public func activeClip(at time: TimeInterval) -> ScreenMotionClip? {
        guard time.isFinite, let index = lastStartedClipIndex(at: time) else { return nil }
        let clip = clips[index]
        return clip.timing.returnDuration > 0 && time >= clip.timing.effectEndTime ? nil : clip
    }

    public func adjacentPreviousClip(to clip: ScreenMotionClip) -> ScreenMotionClip? {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }),
              index > clips.startIndex else { return nil }
        let previous = clips[index - 1]
        return abs(previous.timing.endTime - clip.timing.startTime) <= ZoomInterpolator.adjacencyTolerance
            ? previous
            : nil
    }

    public func sample(
        at time: TimeInterval,
        base: ScreenMotionState,
        motion: MotionStyle = MotionStyle(),
        anchorViewport: ScreenAnchorViewport? = nil,
        automaticFocus: NormalizedPoint? = nil,
        inheritedAutomaticFocus: NormalizedPoint? = nil
    ) -> ScreenMotionState {
        sampleLayout(
            at: time,
            base: base,
            motion: motion,
            anchorViewport: anchorViewport,
            automaticFocus: automaticFocus,
            inheritedAutomaticFocus: inheritedAutomaticFocus
        ).state
    }

    /// Render-facing sampling keeps translation in pixels. Converting a moving,
    /// scaled card back into normalized position divides by
    /// `canvas - scaledCard`; that denominator crosses zero when the card grows
    /// through canvas size and caused the project-01 one-frame jump.
    public func sampleLayout(
        at time: TimeInterval,
        base: ScreenMotionState,
        motion: MotionStyle = MotionStyle(),
        anchorViewport: ScreenAnchorViewport? = nil,
        automaticFocus: NormalizedPoint? = nil,
        inheritedAutomaticFocus: NormalizedPoint? = nil
    ) -> ScreenMotionSample {
        guard usesIndexedEvaluation, time.isFinite else {
            return sampleLayoutByScanning(
                at: time,
                base: base,
                motion: motion,
                anchorViewport: anchorViewport,
                automaticFocus: automaticFocus,
                inheritedAutomaticFocus: inheritedAutomaticFocus
            )
        }
        guard let index = lastStartedClipIndex(at: time) else {
            return Self.layoutSample(
                for: base,
                viewport: anchorViewport,
                framing: .placement
            )
        }
        let clip = clips[index]
        let clipTarget = clip.resolvedTarget(automaticFocus: automaticFocus)
        if time < clip.timing.endTime {
            let inherited: ScreenMotionState
            let inheritedFraming: ScreenMotionFraming
            if index > clips.startIndex {
                let previous = clips[index - 1]
                let touches = abs(previous.timing.endTime - clip.timing.startTime)
                    <= ZoomInterpolator.adjacencyTolerance
                if !touches && previous.timing.returnDuration > 0.000_1 {
                    inherited = base
                    inheritedFraming = .placement
                } else {
                    inherited = previous.resolvedTarget(
                        automaticFocus: touches ? inheritedAutomaticFocus : nil
                    )
                    inheritedFraming = .focus
                }
            } else {
                inherited = base
                inheritedFraming = .placement
            }
            let leadIn = clip.paceMode == .slowPush
                ? clip.timing.duration
                : min(clip.timing.leadInDuration, clip.timing.duration)
            guard leadIn > 0.000_1 else {
                return Self.layoutSample(
                    for: clipTarget,
                    viewport: anchorViewport,
                    framing: .focus
                )
            }
            let local = min((time - clip.timing.startTime) / leadIn, 1)
            let linear = clip.timing.leadInProgressOffset
                + (1 - clip.timing.leadInProgressOffset) * local
            let progress = clip.paceMode == .slowPush
                ? ZoomBezierCurve.slowPush.value(at: linear)
                : ZoomInterpolator.easedProgress(
                    linear,
                    preset: clip.timing.easing,
                    customCurve: clip.timing.customCurve,
                    motion: motion
                )
            return Self.interpolateLayout(
                from: inherited,
                to: clipTarget,
                progress: progress,
                anchorViewport: anchorViewport,
                fromFraming: inheritedFraming,
                toFraming: .focus,
                inheritedProjectionAnchor: inheritedFraming == .focus ? inherited.position : nil,
                projectionAnchor: clipTarget.position
            )
        }
        // A subframe gap still counts as a joined keyframe. Hold the outgoing
        // plane until the next clip starts; a dormant return must not insert
        // one frame of the untransformed base between the two targets.
        if touchesNextClip(after: index) {
            return Self.layoutSample(
                for: clipTarget,
                viewport: anchorViewport,
                framing: .focus
            )
        }
        if let falling = returnFalloff(
            index: index,
            base: base,
            time: time,
            motion: motion,
            anchorViewport: anchorViewport,
            automaticFocus: automaticFocus
        ) {
            return falling
        }
        return clip.timing.returnDuration > 0.000_1
            ? Self.layoutSample(
                for: base,
                viewport: anchorViewport,
                framing: .placement
            )
            : Self.layoutSample(
                for: clipTarget,
                viewport: anchorViewport,
                framing: .focus
            )
    }

    /// Compatibility path for malformed caller-constructed tracks. Persisted
    /// projects are validated and always take the indexed path above.
    private func sampleLayoutByScanning(
        at time: TimeInterval,
        base: ScreenMotionState,
        motion: MotionStyle,
        anchorViewport: ScreenAnchorViewport?,
        automaticFocus: NormalizedPoint? = nil,
        inheritedAutomaticFocus: NormalizedPoint? = nil
    ) -> ScreenMotionSample {
        var inherited = base
        var inheritedFraming = ScreenMotionFraming.placement
        var previousIndex: Int?
        for (index, clip) in clips.enumerated() {
            guard clip.timing.startTime.isFinite,
                  clip.timing.duration.isFinite,
                  clip.timing.duration > 0 else { continue }
            if time < clip.timing.startTime {
                if let previousIndex,
                   let falling = returnFalloff(
                       index: previousIndex,
                       base: base,
                       time: time,
                       motion: motion,
                       anchorViewport: anchorViewport,
                       automaticFocus: automaticFocus
                   ) {
                    return falling
                }
                return Self.layoutSample(
                    for: inherited,
                    viewport: anchorViewport,
                    framing: inheritedFraming
                )
            }
            let clipTarget = clip.resolvedTarget(automaticFocus: automaticFocus)
            if time < clip.timing.endTime {
                // 进入过渡按 leadInDuration 插值，之后到 endTime 保持目标；
                // 缓缓推进模式按整段 duration 持续过渡到 endTime。
                let leadIn = clip.paceMode == .slowPush
                    ? clip.timing.duration
                    : min(clip.timing.leadInDuration, clip.timing.duration)
                guard leadIn > 0.000_1 else {
                    return Self.layoutSample(
                        for: clipTarget,
                        viewport: anchorViewport,
                        framing: .focus
                    )
                }
                let local = min((time - clip.timing.startTime) / leadIn, 1)
                let linear = clip.timing.leadInProgressOffset
                    + (1 - clip.timing.leadInProgressOffset) * local
                let progress = clip.paceMode == .slowPush
                    ? ZoomBezierCurve.slowPush.value(at: linear)
                    : ZoomInterpolator.easedProgress(
                        linear,
                        preset: clip.timing.easing,
                        customCurve: clip.timing.customCurve,
                        motion: motion
                    )
                return Self.interpolateLayout(
                    from: inherited,
                    to: clipTarget,
                    progress: progress,
                    anchorViewport: anchorViewport,
                    fromFraming: inheritedFraming,
                    toFraming: .focus,
                    inheritedProjectionAnchor: inheritedFraming == .focus ? inherited.position : nil,
                    projectionAnchor: clipTarget.position
                )
            }
            let touchesNext = touchesNextClip(after: index)
            if !touchesNext && clip.timing.returnDuration > 0.000_1 {
                inherited = base
                inheritedFraming = .placement
            } else {
                inherited = clip.resolvedTarget(
                    automaticFocus: touchesNext ? inheritedAutomaticFocus : automaticFocus
                )
                inheritedFraming = .focus
            }
            previousIndex = index
        }
        if let previousIndex,
           let falling = returnFalloff(
               index: previousIndex,
               base: base,
               time: time,
               motion: motion,
               anchorViewport: anchorViewport,
               automaticFocus: automaticFocus
           ) {
            return falling
        }
        guard let previousIndex else {
            return Self.layoutSample(
                for: inherited,
                viewport: anchorViewport,
                framing: inheritedFraming
            )
        }
        return clips[previousIndex].timing.returnDuration > 0.000_1
            ? Self.layoutSample(
                for: base,
                viewport: anchorViewport,
                framing: .placement
            )
            : Self.layoutSample(
                for: inherited,
                viewport: anchorViewport,
                framing: inheritedFraming
            )
    }

    public func clips(influencing window: Range<TimeInterval>) -> [ScreenMotionClip] {
        guard usesIndexedEvaluation else { return clips }
        return TimelineTrackOrdering.influencing(
            clips, from: lastStartedClipIndex(at: window.lowerBound),
            through: lastStartedClipIndex(at: window.upperBound + ZoomInterpolator.adjacencyTolerance),
            in: window, timing: \.timing
        )
    }

    private func lastStartedClipIndex(at time: TimeInterval) -> Int? {
        var lower = clips.startIndex
        var upper = clips.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if clips[middle].timing.startTime <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower > clips.startIndex ? lower - 1 : nil
    }

    private func touchesNextClip(after index: Int) -> Bool {
        clips.indices.contains(index + 1)
            && abs(clips[index + 1].timing.startTime - clips[index].timing.endTime)
                <= ZoomInterpolator.adjacencyTolerance
    }

    /// 结尾回落窗口：从片段自身目标平滑回到基础状态，仅在片段没有相接的
    /// 后继时生效；窗口结束后保持基础状态。
    private func returnFalloff(
        index: Int,
        base: ScreenMotionState,
        time: TimeInterval,
        motion: MotionStyle,
        anchorViewport: ScreenAnchorViewport? = nil,
        automaticFocus: NormalizedPoint? = nil
    ) -> ScreenMotionSample? {
        let clip = clips[index]
        guard clip.timing.returnDuration > 0.000_1 else { return nil }
        if touchesNextClip(after: index) {
            return nil
        }
        guard time <= clip.timing.endTime + clip.timing.returnDuration else { return nil }
        let local = min(max((time - clip.timing.endTime) / clip.timing.returnDuration, 0), 1)
        let linear = clip.timing.returnProgressOffset
            + (1 - clip.timing.returnProgressOffset) * local
        let progress = ZoomInterpolator.easedProgress(
            linear,
            preset: clip.timing.easing,
            customCurve: clip.timing.customCurve,
            motion: motion
        )
        let resolvedFrom = clip.resolvedTarget(automaticFocus: automaticFocus)
        return Self.interpolateLayout(
            from: resolvedFrom,
            to: base,
            progress: progress,
            anchorViewport: anchorViewport,
            fromFraming: .focus,
            toFraming: .placement,
            projectionAnchor: resolvedFrom.position
        )
    }

    private static func interpolateLayout(
        from: ScreenMotionState,
        to: ScreenMotionState,
        progress: Double,
        anchorViewport: ScreenAnchorViewport? = nil,
        fromFraming: ScreenMotionFraming,
        toFraming: ScreenMotionFraming,
        inheritedProjectionAnchor: NormalizedPoint? = nil,
        projectionAnchor: NormalizedPoint
    ) -> ScreenMotionSample {
        let t = min(max(progress, 0), 1)
        let position: NormalizedPoint
        if let viewport = anchorViewport {
            // rect 空间线性插值：缩放锚点全程钉在两端 rect 连线上，
            // 不会先居中放大再漂移。
            let scaledW0 = from.scale * viewport.fittedWidth
            let scaledW1 = to.scale * viewport.fittedWidth
            let scaledW = mix(scaledW0, scaledW1, t)
            let ux = mix(
                from.position.x * (viewport.canvasWidth - scaledW0),
                to.position.x * (viewport.canvasWidth - scaledW1),
                t
            )
            let scaledH0 = from.scale * viewport.fittedHeight
            let scaledH1 = to.scale * viewport.fittedHeight
            let scaledH = mix(scaledH0, scaledH1, t)
            let uy = mix(
                from.position.y * (viewport.canvasHeight - scaledH0),
                to.position.y * (viewport.canvasHeight - scaledH1),
                t
            )
            let denomX = viewport.canvasWidth - scaledW
            let denomY = viewport.canvasHeight - scaledH
            // 中间态 pos 允许超出 0...1（rect 线性路径在放大过渡中需要）；
            // 只有持久化的目标值要求 0...1，采样插值不受此限。
            position = NormalizedPoint(
                x: abs(denomX) > 0.001
                    ? ux / denomX
                    : mix(from.position.x, to.position.x, t),
                y: abs(denomY) > 0.001
                    ? uy / denomY
                    : mix(from.position.y, to.position.y, t)
            )
        } else {
            position = NormalizedPoint(
                x: mix(from.position.x, to.position.x, t),
                y: mix(from.position.y, to.position.y, t)
            )
        }
        let state = ScreenMotionState(
            position: position,
            scale: mix(from.scale, to.scale, t),
            rotationX: mixAngle(from.rotationX, to.rotationX, t),
            rotationY: mixAngle(from.rotationY, to.rotationY, t),
            rotationZ: mixAngle(from.rotationZ, to.rotationZ, t),
            perspective: mix(from.perspective, to.perspective, t)
        )
        let manualOffset: CompositionPoint? = anchorViewport.map { viewport in
            let fromOffset = directOffset(
                for: from,
                viewport: viewport,
                framing: fromFraming
            )
            let toOffset = directOffset(
                for: to,
                viewport: viewport,
                framing: toFraming
            )
            return CompositionPoint(
                x: mix(fromOffset.x, toOffset.x, t),
                y: mix(fromOffset.y, toOffset.y, t)
            )
        }
        return ScreenMotionSample(
            state: state,
            manualOffset: manualOffset,
            // A first entry from the flat base keeps the authored pivot from
            // its first frame. A previously tilted target already has a pivot:
            // carry it into the next transition and move it with the same
            // eased progress as the plane, rather than jumping to a new pivot
            // while the old rotation is still fully applied.
            projectionAnchor: inheritedProjectionAnchor.map { inherited in
                NormalizedPoint(
                    x: mix(inherited.x, projectionAnchor.x, t),
                    y: mix(inherited.y, projectionAnchor.y, t)
                )
            } ?? projectionAnchor
        )
    }

    private static func layoutSample(
        for state: ScreenMotionState,
        viewport: ScreenAnchorViewport?,
        framing: ScreenMotionFraming
    ) -> ScreenMotionSample {
        ScreenMotionSample(
            state: state,
            manualOffset: viewport.map {
                directOffset(for: state, viewport: $0, framing: framing)
            },
            projectionAnchor: state.position
        )
    }

    private static func directOffset(
        for state: ScreenMotionState,
        viewport: ScreenAnchorViewport,
        framing: ScreenMotionFraming
    ) -> CompositionPoint {
        let cardScale = state.scale
        let contentWidth = viewport.fittedWidth * cardScale
        let contentHeight = viewport.fittedHeight * cardScale
        let border = viewport.borderWidthAtScaleOne * cardScale
        let left = border + viewport.decorationLeftAtScaleOne * cardScale
        let right = border + viewport.decorationRightAtScaleOne * cardScale
        let top = border + viewport.decorationTopAtScaleOne * cardScale
        let bottom = border + viewport.decorationBottomAtScaleOne * cardScale
        let decoratedWidth = contentWidth + left + right
        let decoratedHeight = contentHeight + top + bottom
        let contentCenterX: Double
        let contentCenterY: Double
        switch framing {
        case .placement:
            // Solve the content centre from the complete asymmetric card
            // bounds. Base-screen edge values keep chrome and border inside.
            contentCenterX = state.position.x
                * (viewport.canvasWidth - decoratedWidth)
                + contentWidth / 2 + left
            contentCenterY = state.position.y
                * (viewport.canvasHeight - decoratedHeight)
                + contentHeight / 2 + top
        case .focus:
            let focusX = min(max(state.position.x, 0), 1)
            let focusY = min(max(state.position.y, 0), 1)
            // A corner target is a point of interest, not an instruction to
            // pin the complete card to that canvas corner. At high zoom move
            // the selected content point into a central composition-safe area
            // (about 31%/69% at 3x and above), while low zoom retains the
            // familiar edge placement. The point itself remains the 3D pivot.
            let recenter = min(max((cardScale - 1) / 2, 0), 1) * 0.62
            let boundedX = left
                + focusX * max(viewport.canvasWidth - left - right, 0)
            let boundedY = top
                + focusY * max(viewport.canvasHeight - top - bottom, 0)
            // Recentring refers to the complete card, just like placement.
            // Keep the content's inset from that centre at every scale so a
            // centred 3D target does not drift when it has a top toolbar.
            let targetX = mix(boundedX, (viewport.canvasWidth + left - right) / 2, recenter)
            let targetY = mix(boundedY, (viewport.canvasHeight + top - bottom) / 2, recenter)
            contentCenterX = targetX + (0.5 - focusX) * contentWidth
            contentCenterY = targetY + (0.5 - focusY) * contentHeight
        }
        return CompositionPoint(
            x: contentCenterX - viewport.canvasWidth / 2,
            y: contentCenterY - viewport.canvasHeight / 2
        )
    }

    private static func mix(_ from: Double, _ to: Double, _ progress: Double) -> Double {
        from + (to - from) * progress
    }

    private static func mixAngle(_ from: Double, _ to: Double, _ progress: Double) -> Double {
        var delta = (to - from).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return from + delta * progress
    }
}
