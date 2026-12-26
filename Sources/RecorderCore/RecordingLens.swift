import Foundation

public enum RecordingLensMode: String, Codable, CaseIterable, Sendable {
    case classic = "经典"
    case continuous = "连续"
}

public enum LensFocusDirection: String, Codable, CaseIterable, Sendable {
    case automatic = "自动"
    case manual = "手动"
}

public enum LensTexture: String, Codable, CaseIterable, Sendable {
    case none, crt, vhs, fisheye, film, macro, prism

    public var animates: Bool { self == .crt || self == .vhs || self == .film }
}

/// A nil override follows the scene. An explicit .none keeps this shot
/// unstyled even when the scene has a texture.
public struct LensTextureSettings: Codable, Equatable, Sendable {
    public var style: LensTexture
    public var strength: Double
    public var scanlineStrength: Double

    public init(style: LensTexture, strength: Double = 0.55, scanlineStrength: Double = 0.5) {
        self.style = style
        self.strength = strength
        self.scanlineStrength = scanlineStrength
    }

    var isValid: Bool {
        (0...1).contains(strength) && (0...1).contains(scanlineStrength)
    }

    /// A 3D pose and a zoom share one screen. Identical looks remain
    /// continuous, different looks pass through the clean frame.
    static func resolve(zoom: Self, spatial: Self, zoomWeight: Double, spatialWeight: Double,
                        envelope: Double, zoomOnTop: Bool) -> Self {
        var result = zoom
        if spatialWeight <= 0 { result.strength *= zoomWeight; return result }
        if zoomWeight <= 0 {
            result = spatial
            result.strength *= spatialWeight
            return result
        }
        let t = zoomOnTop ? zoomWeight : 1 - spatialWeight
        return blend(from: spatial, to: zoom, progress: t, envelope: envelope)
    }

    static func blend(from spatial: Self, to zoom: Self, progress t: Double, envelope: Double = 1) -> Self {
        var result = zoom
        if zoom.style == spatial.style {
            result.strength = (spatial.strength + (zoom.strength - spatial.strength) * t) * envelope
            result.scanlineStrength = spatial.scanlineStrength + (zoom.scanlineStrength - spatial.scanlineStrength) * t
        } else if spatial.style == .none {
            result.strength *= envelope * t
        } else if zoom.style == .none {
            result = spatial
            result.strength *= envelope * (1 - t)
        } else {
            result = t < 0.5 ? spatial : zoom
            let fade = abs(2 * t - 1)
            result.strength *= envelope * fade * fade * (3 - 2 * fade)
        }
        return result
    }
}

public struct RecordingLens: Codable, Equatable, Sendable {
    /// Absent in older documents. Those looks were always gated by a shot.
    public var effectScope: ScreenEffectScope?
    /// Nil on a scene or an older, fully authored shot. New local adjustments
    /// own only the groups the user actually touched.
    public var overrides: LensComponents?
    public var mode: RecordingLensMode = .classic
    /// Half width of the quiet area, in fractions of the visible frame.
    public var threshold = 0.22
    public var motionBlurEnabled = false
    public var motionBlurStrength = 0.4
    public var usesDiagonalFocus = false
    public var depth = 0.55
    public var focusDirection: LensFocusDirection = .automatic
    /// Clockwise degrees in the output canvas when direction is manual.
    public var focusAngle = -18.0
    public var texture: LensTexture = .none
    public var textureStrength = 0.55
    public var scanlineStrength = 0.5
    public var textureSettings: LensTextureSettings {
        get { .init(style: texture, strength: textureStrength, scanlineStrength: scanlineStrength) }
        set {
            texture = newValue.style
            textureStrength = newValue.strength
            scanlineStrength = newValue.scanlineStrength
        }
    }
    public var vignetteEnabled = false
    public var vignetteStrength = 0.3

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case effectScope, overrides
        case texture, textureStrength, scanlineStrength
        case mode, threshold, depth, diagonalFocus, focusDirection, focusAngle
        case motionBlurEnabled, motionBlurStrength, vignetteEnabled, vignetteStrength
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        effectScope = try values.decodeIfPresent(ScreenEffectScope.self, forKey: .effectScope)
        overrides = try values.decodeIfPresent(LensComponents.self, forKey: .overrides)
        // Old cinematic shots keep their tracking and optical effects. Only an
        // explicit screen-motion clip can supply a spatial pose now.
        let cinematic = try values.decodeIfPresent(String.self, forKey: .mode) == "电影"
        mode = cinematic ? .continuous : try values.decodeIfPresent(RecordingLensMode.self, forKey: .mode) ?? mode
        threshold = try values.decodeIfPresent(Double.self, forKey: .threshold) ?? threshold
        depth = try values.decodeIfPresent(Double.self, forKey: .depth) ?? depth
        motionBlurEnabled = try values.decodeIfPresent(Bool.self, forKey: .motionBlurEnabled) ?? cinematic
        motionBlurStrength = try values.decodeIfPresent(Double.self, forKey: .motionBlurStrength) ?? motionBlurStrength
        usesDiagonalFocus = try values.decodeIfPresent(Bool.self, forKey: .diagonalFocus) ?? cinematic
        focusDirection = try values.decodeIfPresent(LensFocusDirection.self, forKey: .focusDirection) ?? focusDirection
        focusAngle = try values.decodeIfPresent(Double.self, forKey: .focusAngle) ?? focusAngle
        texture = try values.decodeIfPresent(LensTexture.self, forKey: .texture) ?? texture
        scanlineStrength = try values.decodeIfPresent(Double.self, forKey: .scanlineStrength) ?? scanlineStrength
        textureStrength = try values.decodeIfPresent(Double.self, forKey: .textureStrength) ?? textureStrength
        vignetteEnabled = try values.decodeIfPresent(Bool.self, forKey: .vignetteEnabled) ?? vignetteEnabled
        vignetteStrength = try values.decodeIfPresent(Double.self, forKey: .vignetteStrength) ?? vignetteStrength
    }

    public func encode(to encoder: Encoder) throws {
        let defaults = RecordingLens()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(effectScope, forKey: .effectScope)
        try values.encodeIfPresent(overrides, forKey: .overrides)
        try values.encode(mode, forKey: .mode)
        try values.encode(threshold, forKey: .threshold)
        try values.encode(depth, forKey: .depth)
        // Preserve fingerprints for shots with no optical effects.
        if motionBlurEnabled { try values.encode(true, forKey: .motionBlurEnabled) }
        if motionBlurStrength != defaults.motionBlurStrength { try values.encode(motionBlurStrength, forKey: .motionBlurStrength) }
        if usesDiagonalFocus { try values.encode(true, forKey: .diagonalFocus) }
        if focusDirection != .automatic { try values.encode(focusDirection, forKey: .focusDirection) }
        if focusAngle != defaults.focusAngle { try values.encode(focusAngle, forKey: .focusAngle) }
        if texture != .none { try values.encode(texture, forKey: .texture) }
        if scanlineStrength != defaults.scanlineStrength { try values.encode(scanlineStrength, forKey: .scanlineStrength) }
        if textureStrength != defaults.textureStrength { try values.encode(textureStrength, forKey: .textureStrength) }
        if vignetteEnabled { try values.encode(true, forKey: .vignetteEnabled) }
        if vignetteStrength != defaults.vignetteStrength { try values.encode(vignetteStrength, forKey: .vignetteStrength) }
    }

    var isValid: Bool {
        (0.08...0.38).contains(threshold) && (0...1).contains(depth)
            && (0...1).contains(motionBlurStrength) && (0...1).contains(vignetteStrength)
            && textureSettings.isValid && (-90...90).contains(focusAngle)
    }

    static let ease = ZoomBezierCurve(x1: 0.48, y1: 0, x2: 0.21, y2: 1)
}

extension MotionStyle {
    func withShotLens(_ lens: RecordingLens?) -> Self {
        guard let lens else { return self }
        var style = self
        style.lens = lens
        return style
    }
}

public extension RecorderProject {
    /// Tracking and motion blur belong to the shot. A scoped screen look
    /// follows the picture at the playhead, unless the shot overrides it.
    func recordingLens(for clip: ZoomAnimationClip, currentScene: RecordingLens? = nil) -> RecordingLens {
        recordingLens(at: clip.startTime, override: clip.lensOverride, texture: clip.textureOverride,
                      currentScene: currentScene)
    }

    func recordingLens(for clip: ScreenMotionClip, currentScene: RecordingLens? = nil) -> RecordingLens {
        recordingLens(at: clip.timing.startTime, override: clip.lensOverride, texture: clip.textureOverride,
                      currentScene: currentScene)
    }

    /// A legacy shot initially inherits the look at its first frame. Moving
    /// that frame to another scene must not restyle an existing shot. Only
    /// materialize an override if crossing the cut would change the result.
    func carriedLens(from start: Double, to newStart: Double, override: RecordingLens?,
                     texture: LensTextureSettings?) -> RecordingLens? {
        guard start != newStart else { return override }
        let original = recordingLens(at: start, override: override, texture: texture)
        let destination = recordingLens(at: newStart, override: override, texture: texture)
        guard original != destination else { return override }
        if original.effectScope == nil && destination.effectScope == nil { return original }
        let changed = original.editedComponents(from: destination).intersection(.movement)
        guard !changed.isEmpty else { return override }
        var carried = original
        carried.overrides = (override.map { $0.overrides ?? .all } ?? []).union(changed)
        return carried
    }

    private func recordingLens(at start: TimeInterval, override: RecordingLens?,
                               texture: LensTextureSettings?, currentScene: RecordingLens? = nil) -> RecordingLens {
        var scene = timeline.recordingSegment(atOutputTime: start)?.sceneStyle?.motion.lens ?? motion.lens
        // Legacy projects resolve all optical parameters at the shot start.
        // Keep that behaviour until a scene explicitly opts into coverage.
        if var current = currentScene, current != scene,
           current.effectScope != nil || scene.effectScope != nil {
            current.overrides = .appearance
            scene = current.resolved(over: scene)
            scene.effectScope = current.effectScope
        }
        var lens = override?.resolved(over: scene) ?? scene
        // Existing texture edits (including “apply to all”) remain independent.
        if let texture { lens.textureSettings = texture }
        return lens
    }
}

public enum ScreenEntrance: String, Codable, CaseIterable, Sendable {
    case bottom = "下方"
    case left = "左侧"
    case right = "右侧"
    case top = "上方"
}

extension ZoomAnimationClip {
    var usesRecordingLens: Bool {
        origin == .automatic && target == .recording && paceMode == .hold && movementGroupID == nil
    }

    /// The default continuous move has the same timing with or without a
    /// pointer track. Resolve it before comparing clips as well as at playback.
    var withContinuousEasing: Self {
        guard easing == .spring, usesRecordingLens else { return self }
        var resolved = self
        resolved.easing = .custom
        resolved.customCurve = RecordingLens.ease
        return resolved
    }
}

private struct FramingKey: Hashable {
    let id: UUID
    let start, end, x, y, scale, threshold: Double
    let crop: NormalizedCrop
    let projected: Bool
}

struct LensPose {
    var focus: NormalizedPoint
    var opticalFocus: NormalizedPoint?
    var velocity = SIMD2<Double>.zero
}

/// Scoped to a single immutable pointer map. Seeking and out-of-order export
/// see the same framing, independently of display cadence and playback history.
final class RecordingLensCache: @unchecked Sendable {
    private let lock = NSLock()
    private var pinned: Set<Double>?
    private var last: (clips: [ZoomAnimationClip], crop: NormalizedCrop, spatial: [ScreenMotionClip],
                       sequence: SourceSequence?, lens: RecordingLens?, result: ZoomAnimationTrack)?
    fileprivate let paths = BoundedMemoizationCache<FramingKey, [LensPose]>(capacity: 4)

    /// Before bounds were checked at capture, a pointer on another display
    /// could pin to exactly 0 or 1 for minutes. A single edge click is valid.
    /// Only suppress sustained runs with travel along the same clipped edge.
    private static func legacyEdgeClicks(_ pointer: ProjectPointerTrack) -> Set<Double> {
        var skipped = Set<Double>()
        for segment in pointer.segments {
            let events = segment.track.events
            var run: [Int] = []
            var edge: Int?
            func finish() {
                guard let lo = run.first, let hi = run.last, run.count >= 3,
                      events[hi].time - events[lo].time >= 2, let edge else { return }
                let along = run.map { edge < 2 ? events[$0].location.y : events[$0].location.x }
                guard (along.max() ?? 0) - (along.min() ?? 0) > 0.04 else { return }
                let pinnedCount = events[lo...hi].reduce(0) { count, event in
                    count + (event.location.edge == edge ? 1 : 0)
                }
                if Double(pinnedCount) >= Double(hi - lo + 1) * 0.90 {
                    for i in run { skipped.insert(events[i].time) }
                }
            }
            for i in events.indices where events[i].kind != .move {
                let current = events[i].location.edge
                if current != edge {
                    finish()
                    run.removeAll(keepingCapacity: true)
                    edge = current
                }
                if edge != nil { run.append(i) }
            }
            finish()
        }
        return skipped
    }

    func track(_ source: ZoomAnimationTrack, crop: NormalizedCrop, pointer: ProjectPointerTrack,
               project: RecorderProject? = nil, spatial: ScreenMotionTrack? = nil) -> ZoomAnimationTrack {
        lock.withLock {
            if let last, last.clips == source.animations, last.crop == crop,
               last.spatial == (spatial?.clips ?? []), last.sequence == project?.timeline.sourceSequence,
               last.lens == project?.motion.lens { return last.result }
            guard !source.animations.isEmpty else { return source }
            if pinned == nil { pinned = Self.legacyEdgeClicks(pointer) }
            let excluded = pinned ?? []
            var clips: [ZoomAnimationClip] = []
            func canJoin(_ a: ZoomAnimationClip, _ b: ZoomAnimationClip) -> Bool {
                // Never fill a short gap that belongs to an authored 3D shot.
                if let shot = spatial?.lastStartedClip(at: b.startTime.nextDown),
                   shot.timing.startTime >= a.endTime - ZoomInterpolator.adjacencyTolerance,
                   shot.timing.endTime > a.endTime { return false }
                let first = project?.recordingLens(for: a) ?? a.lensOverride
                let second = project?.recordingLens(for: b) ?? b.lensOverride
                return first?.mode == second?.mode && first?.threshold == second?.threshold
            }
            for var next in source.animations {
                guard next.usesRecordingLens else { clips.append(next); continue }
                next = next.withContinuousEasing
                let entersFrom3D = spatial?.lastStartedClip(at: next.startTime).map {
                    abs($0.timing.endTime - next.startTime) <= ZoomInterpolator.adjacencyTolerance
                } ?? false
                if !entersFrom3D, let index = pointer.segmentIndex(at: next.startTime) {
                    let track = pointer.segments[index].track
                    let events = track.events(from: next.startTime, through: next.endTime.nextDown)
                    let clicks = events.filter { $0.kind != .move }
                    let valid = clicks.filter { crop.includes($0.location) && !excluded.contains($0.time) }
                    if !clicks.isEmpty && valid.isEmpty { continue }
                    // A brief click on one edge followed by an immediate jump
                    // is navigation. Keep both points visible until the pointer
                    // crosses, then arrive on the destination operation.
                    if valid.count > 1, next.enterProgressOffset == 0, next.enterDuration > 0,
                       valid[0].time - next.startTime < 0.75,
                       valid[1].time - valid[0].time < 1.05,
                       valid[1].time + next.enterDuration * 0.5 < next.endTime,
                       clips.last.map({ $0.effectEndTime <= next.startTime }) ?? true,
                       hypot(valid[1].location.x - valid[0].location.x,
                             valid[1].location.y - valid[0].location.y) > 0.44 {
                        next.startTime = max(next.startTime, valid[1].time - next.enterDuration * 0.5)
                    }
                }
                if var prior = clips.last, prior.usesRecordingLens,
                   prior.scale == next.scale, prior.easing == next.easing,
                   prior.customCurve == next.customCurve, canJoin(prior, next),
                   prior.exitProgressOffset == 0, next.enterProgressOffset == 0,
                   let index = pointer.segmentIndex(at: prior.endTime.nextDown),
                   pointer.segmentIndex(at: next.startTime) == index {
                    let gap = next.startTime - prior.endTime
                    // The previous clip may have panned far from its initial click.
                    let end = ProjectPointerTrack.interpolatedRawPosition(
                        at: prior.endTime.nextDown, in: pointer.segments[index].track.events) ?? prior.focus
                    let near = hypot(next.focus.x - end.x, next.focus.y - end.y) < 0.28
                    if gap >= 0, gap <= (near ? 1.0 : 0.36), prior.exitDuration > 0 || gap == 0 {
                        prior.endTime = next.endTime
                        prior.exitDuration = next.exitDuration
                        prior.exitProgressOffset = next.exitProgressOffset
                        prior.preferredExitDuration = next.preferredExitDuration
                        clips[clips.count - 1] = prior
                        continue
                    }
                }
                clips.append(next)
            }
            let result = ZoomAnimationTrack(clips)
            last = (source.animations, crop, spatial?.clips ?? [], project?.timeline.sourceSequence,
                    project?.motion.lens, result)
            return result
        }
    }
}

private extension NormalizedPoint {
    var edge: Int? {
        if x == 0 { return 0 }
        if x == 1 { return 1 }
        if y == 0 { return 2 }
        if y == 1 { return 3 }
        return nil
    }
}

private extension NormalizedCrop {
    func includes(_ point: NormalizedPoint) -> Bool {
        point.x >= x && point.x <= x + width && point.y >= y && point.y <= y + height
    }
}

extension ProjectPointerTrack {
    func lensPose(at time: Double, clip: ZoomAnimationClip, lens: RecordingLens,
                  crop: NormalizedCrop, projected: Bool) -> LensPose {
        let m = min(6, max(1, clip.scale))
        let limit = min(0.38, max(0.08, lens.threshold))
        let key = FramingKey(id: clip.id, start: clip.startTime, end: clip.endTime,
            x: clip.focus.x, y: clip.focus.y, scale: m, threshold: limit, crop: crop, projected: projected)
        let rate = 60.0
        let path = lensCache.paths.value(for: key) {
            // Flat zooms crop a viewport and must not overscroll. The 3D
            // target is a pivot on the entire card. Clamping it to the flat
            // viewport strands controls near the edge outside the canvas.
            let half = projected ? 0 : 0.5 / m
            func local(_ p: NormalizedPoint) -> NormalizedPoint {
                NormalizedPoint(x: (p.x - crop.x) / crop.width, y: (p.y - crop.y) / crop.height)
            }
            // Only use events from the retained span. In particular no future
            // mouse motion may leak through the filter into a pullback.
            let start = clip.startTime, end = clip.endTime.nextDown
            let count = Int(ceil((end - start) * rate)) + 1
            var focus = local(clip.focus).constrained(to: half)
            var follow = start
            if let index = segmentIndex(at: start) {
                let taps = segments[index].track.events(from: start, through: min(end, start + 1.35))
                    .filter { $0.kind != .move && crop.includes($0.location) }
                if let first = taps.first, first.time < start + 0.75 {
                    follow = first.time + 0.04
                    focus = local(first.location).constrained(to: half)
                }
            }
            var goal = [SIMD2<Double>]()
            goal.reserveCapacity(count)
            var positions = [SIMD2<Double>]()
            var p = focus
            // Preserve the same quiet region in the interior. Near an
            // edge, soften the margin before filtering the path. Low-power
            // tilted cards have less room to keep an edge control in view.
            let edgeLimit = min(limit, 0.035 + min(0.12, max(0, m - 1.25) * 0.08))
            func radius(_ coordinate: Double) -> Double {
                guard projected else { return limit / m }
                let distance = max(0, min(coordinate, 1 - coordinate))
                let u = min(1, distance * m / 0.32)
                return (edgeLimit + (limit - edgeLimit) * u * u * (3 - 2 * u)) / m
            }
            for i in 0..<count {
                let t = min(end, start + Double(i) / rate)
                if let s = segmentIndex(at: t),
                   let raw = Self.interpolatedRawPosition(at: t, in: segments[s].track.events),
                   crop.includes(raw) {
                    p = local(raw)
                }
                if t >= follow {
                    // Move just the excess. Recentring on every boundary crossing
                    // makes the lens hunt between neighbouring controls.
                    let rx = radius(p.x), ry = radius(p.y)
                    focus.x = min(max(focus.x, p.x - rx), p.x + rx)
                    focus.y = min(max(focus.y, p.y - ry), p.y + ry)
                    focus = focus.constrained(to: half)
                }
                goal.append(SIMD2(focus.x, focus.y))
                positions.append(SIMD2(p.x, p.y))
            }
            // Smooth the point of attention independently from framing. A
            // clicked edge button stays sharp even when it cannot be centred.
            func smooth<V: SIMD>(_ values: inout [V]) where V.Scalar == Double {
                let r = 9
                // Extend the endpoints, never wrap across a cut.
                for _ in 0..<3 {
                    var sum = values[0] * Double(r)
                    for i in 0...r { sum += values[min(i, count - 1)] }
                    var next = values
                    for i in values.indices {
                        next[i] = sum / Double(2 * r + 1)
                        sum += values[min(i + r + 1, count - 1)] - values[max(i - r, 0)]
                    }
                    values = next
                }
            }
            smooth(&goal)
            smooth(&positions)
            return goal.indices.map { i in
                let f = goal[i], optical = positions[i]
                let v = goal[min(i + 1, count - 1)] - goal[max(i - 1, 0)]
                return LensPose(focus: NormalizedPoint(
                    x: crop.x + f.x * crop.width, y: crop.y + f.y * crop.height),
                    opticalFocus: NormalizedPoint(
                        x: crop.x + optical.x * crop.width, y: crop.y + optical.y * crop.height),
                    velocity: i == count - 1 ? .zero : SIMD2(v.x, v.y) * (rate / 2))
            }
        }
        let lead = 0.04 * (m / 1.65) * sqrt(0.28 / (0.5 - limit))
        let sample = min(Double(path.count - 1), max(0, (time - clip.startTime + lead) * rate))
        let i = Int(sample), k = sample - Double(i)
        let a = path[i], b = path[min(i + 1, path.count - 1)]
        // Follow only pans. The zoom envelope exclusively owns magnification,
        // so a rapid crossing cannot pump the scale just before a return.
        let u = a.opticalFocus ?? a.focus, v = b.opticalFocus ?? b.focus
        return LensPose(focus: NormalizedPoint(
            x: a.focus.x + (b.focus.x - a.focus.x) * k,
            y: a.focus.y + (b.focus.y - a.focus.y) * k),
            opticalFocus: NormalizedPoint(x: u.x + (v.x - u.x) * k, y: u.y + (v.y - u.y) * k),
            velocity: a.velocity + (b.velocity - a.velocity) * k)
    }
}
