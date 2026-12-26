import Foundation

/// Optical parameters sampled at a camera cut. Disabled effects contribute
/// zero instead of switching a Boolean halfway through the transition.
struct ShotOptics {
    var texture: LensTextureSettings
    var blur: Double
    var depth: Double
    var vignette: Double
    private var angle: Double
    private var manual: Double

    init(_ lens: RecordingLens) {
        texture = lens.textureSettings
        blur = lens.motionBlurEnabled ? lens.motionBlurStrength : 0
        depth = lens.usesDiagonalFocus ? lens.depth : 0
        vignette = lens.vignetteEnabled ? lens.vignetteStrength : 0
        angle = lens.focusAngle * .pi / 180
        manual = lens.focusDirection == .manual ? 1 : 0
    }

    // A focus band is a line. Its period is 180°, not one revolution.
    private static func interpolateAngle(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a).remainder(dividingBy: .pi) * t
    }

    func focusAngle(automatic: Double) -> Double {
        if manual == 1 { return angle }
        return Self.interpolateAngle(automatic, angle, manual)
    }

    func blending(to other: Self, progress: Double) -> Self {
        if progress <= 0 { return self }
        if progress >= 1 { return other }
        var result = self
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * progress }
        result.texture = .blend(from: texture, to: other.texture, progress: progress)
        result.blur = mix(blur, other.blur)
        result.depth = mix(depth, other.depth)
        result.vignette = mix(vignette, other.vignette)
        // An inactive band has no direction. Do not turn the visible band
        // toward a stored but disabled angle while it fades.
        if depth == 0 {
            result.angle = other.angle
            result.manual = other.manual
        } else if other.depth > 0 {
            result.manual = mix(manual, other.manual)
            if manual == 0 { result.angle = other.angle }
            else if other.manual > 0 { result.angle = Self.interpolateAngle(angle, other.angle, progress) }
        }
        return result
    }

    private mutating func take(_ fields: LensComponents, from other: Self) {
        if fields.contains(.focus) {
            depth = other.depth
            manual = other.manual
            angle = other.angle
        }
        if fields.contains(.vignette) { vignette = other.vignette }
        if fields.contains(.texture) { texture = other.texture }
    }

    /// Resolve intensity once, after zoom and spatial shots have handed off.
    /// A shared 20% look and a 60% shot therefore go 20 → 60 → 20. Motion
    /// blur stays tied to actual camera velocity, even under a timed look.
    func screenLook(scene: RecordingLens, shotWeight: Double, clips: [ScreenEffectClip],
                    at time: Double, duration: Double, bypass: Bool = false) -> Self {
        if bypass {
            // Keep camera geometry and velocity blur in the monitor comparison.
            var clean = Self(RecordingLens())
            clean.blur = shotWeight > 0 ? blur : 0
            return clean
        }
        let base = Self(scene.effectScope == .whole ? scene : RecordingLens())
        var look = base.blending(to: self, progress: shotWeight)
        for clip in clips where clip.timing.contains(time) {
            let fields = clip.components
            guard !fields.isEmpty else { continue }
            let weight = clip.weight(at: time, duration: duration)
            let target = Self(clip.lens)
            if weight == 1 {
                look.take(fields, from: target)
                continue
            }
            var start = look
            // Touching ranges hand each shared effect directly to its next
            // value. Changing the right vignette must not pulse the texture.
            let entering = time < clip.timing.startTime + clip.timing.duration / 2
            let edge = entering ? clip.timing.startTime : clip.timing.endTime
            if let neighbor = clips.last(where: {
                $0.id != clip.id && !$0.components.isDisjoint(with: fields)
                    && abs((entering ? $0.timing.endTime : $0.timing.startTime) - edge) < 0.000_001
            }) {
                start.take(fields.intersection(neighbor.components), from: entering ? Self(neighbor.lens) : target)
            }
            look.take(fields, from: start.blending(to: target, progress: weight))
        }
        look.blur = shotWeight > 0 ? blur : 0
        return look
    }

    static func zoom(
        _ shot: ZoomAnimationClip, previous: ZoomAnimationClip?, camera: ZoomAnimationClip?,
        at time: Double, project: RecorderProject, motion: MotionStyle, scene: RecordingLens, sample: ZoomSample
    ) -> Self {
        let next = Self(motion.lens)
        guard let previous, previous.paceMode != .pullBack else { return next }
        let together = abs(previous.endTime - shot.startTime) <= ZoomInterpolator.adjacencyTolerance
        // A continuous camera can also bridge the gap between two nearby
        // operations. Keep the preceding look through the gap, then dissolve.
        let joined = camera.map { $0.startTime < shot.startTime && $0.endTime >= shot.endTime } ?? false
        guard together || joined else { return next }
        let duration = min(shot.duration, together
            ? (shot.paceMode == .hold ? (shot.enterDuration > 0.001 ? shot.enterDuration
                 : motion.defaultZoomTransitionDuration) : shot.duration)
            : 0.18)
        guard duration > 0.0001, time < shot.startTime + duration else { return next }
        let local = max(0, (time - shot.startTime) / duration)
        let progress: Double
        if let transition = sample.manualViewportTransition, !joined {
            progress = transition.progress
        } else if joined || shot.paceMode != .hold {
            progress = RecordingLens.ease.value(at: local)
        } else {
            let clip = motion.lens.mode == .continuous ? shot.withContinuousEasing : shot
            let phase = clip.enterProgressOffset + (1 - clip.enterProgressOffset) * local
            progress = ZoomInterpolator.easedProgress(phase, preset: clip.easing,
                customCurve: clip.customCurve, motion: motion)
        }
        return Self(project.recordingLens(for: previous, currentScene: scene)).blending(to: next, progress: progress)
    }

    static func spatial(
        _ shot: ScreenMotionClip, previous: ScreenMotionClip?, at time: Double,
        project: RecorderProject, motion: MotionStyle, scene: RecordingLens
    ) -> Self {
        let next = Self(motion.lens)
        let duration = shot.entryDuration
        guard let previous, duration > 0.0001,
              time < shot.timing.startTime + duration else { return next }
        let local = max(0, (time - shot.timing.startTime) / duration)
        let offset = shot.timing.leadInProgressOffset
        let progress = ScreenMotionTrack.progress(shot, motion, offset + (1 - offset) * local, returning: false)
        return Self(project.recordingLens(for: previous, currentScene: scene)).blending(to: next, progress: progress.value)
    }
}
