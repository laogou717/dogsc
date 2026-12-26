import Foundation

/// Scope of the shared screen look. A time selection is a separate, timed
/// edit so creating it never removes an existing programme look.
public enum ScreenEffectScope: String, Codable, Sendable {
    case whole, shotsOnly
}

public struct LensComponents: OptionSet, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let tracking = Self(rawValue: 1 << 0)
    public static let motionBlur = Self(rawValue: 1 << 1)
    public static let focus = Self(rawValue: 1 << 2)
    public static let vignette = Self(rawValue: 1 << 3)
    public static let texture = Self(rawValue: 1 << 4)
    public static let movement: Self = [.tracking, .motionBlur]
    public static let appearance: Self = [.focus, .vignette, .texture]
    public static let all: Self = [.movement, .appearance]
}

public extension RecordingLens {
    var hasScreenEffects: Bool {
        usesDiagonalFocus || vignetteEnabled || texture != .none
    }

    /// Empty projects open on the useful default, including projects with no
    /// camera clips. An authored legacy effect keeps its original coverage.
    var editingScope: ScreenEffectScope {
        effectScope ?? (hasScreenEffects ? .shotsOnly : .whole)
    }

    func resolved(over scene: Self) -> Self {
        guard let overrides else { return self }
        var result = scene
        if overrides.contains(.tracking) {
            result.mode = mode
            result.threshold = threshold
        }
        if overrides.contains(.motionBlur) {
            result.motionBlurEnabled = motionBlurEnabled
            result.motionBlurStrength = motionBlurStrength
        }
        if overrides.contains(.focus) {
            result.usesDiagonalFocus = usesDiagonalFocus
            result.depth = depth
            result.focusDirection = focusDirection
            result.focusAngle = focusAngle
        }
        if overrides.contains(.vignette) {
            result.vignetteEnabled = vignetteEnabled
            result.vignetteStrength = vignetteStrength
        }
        if overrides.contains(.texture) { result.textureSettings = textureSettings }
        result.overrides = nil
        return result
    }

    /// Compare to the value before this edit, not to factory defaults. An
    /// explicit "off" is meaningful if a parent turns the effect back on.
    func editedComponents(from old: Self) -> LensComponents {
        var fields: LensComponents = []
        if mode != old.mode || threshold != old.threshold { fields.insert(.tracking) }
        if motionBlurEnabled != old.motionBlurEnabled || motionBlurStrength != old.motionBlurStrength {
            fields.insert(.motionBlur)
        }
        if usesDiagonalFocus != old.usesDiagonalFocus || depth != old.depth
            || focusDirection != old.focusDirection || focusAngle != old.focusAngle { fields.insert(.focus) }
        if vignetteEnabled != old.vignetteEnabled || vignetteStrength != old.vignetteStrength { fields.insert(.vignette) }
        if textureSettings != old.textureSettings { fields.insert(.texture) }
        return fields
    }
}

/// A range on the programme clock. It owns no position, scale, audio cue,
/// pointer tracking or camera movement. Its timing follows the other overlays.
public struct ScreenEffectClip: Identifiable, TimedOverlayClip, Codable, Equatable, Sendable {
    public var id: UUID
    public var timing: OverlayTiming
    public var lens: RecordingLens

    public init(id: UUID = UUID(), timing: OverlayTiming, lens: RecordingLens) {
        self.id = id
        self.timing = timing
        self.lens = lens
    }

    public var components: LensComponents { (lens.overrides ?? .appearance).intersection(.appearance) }

    /// Feather inside the region, never into a neighbouring unselected frame.
    func weight(at time: Double, duration: Double) -> Double {
        guard timing.contains(time) else { return 0 }
        let fade = min(0.18, timing.duration * 0.3)
        guard fade > 0 else { return 0 }
        let left = time - timing.startTime, right = timing.endTime - time
        guard left < fade || right < fade else { return 1 }
        let entering = left < right
        let edge = entering ? timing.startTime : timing.endTime
        if entering ? edge <= 0 : edge >= duration { return 1 }
        let t = min(left, right) / fade
        return t * t * (3 - 2 * t)
    }
}
