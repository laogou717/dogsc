/// Per-project choices, independent of recorded events and their visibility.
/// An older project had a single fader and no choice of sound.
public struct InteractionSoundMix: Codable, Equatable, Sendable {
    public enum Motion: String, CaseIterable, Codable, Sendable { case original, bass }
    public enum Click: String, CaseIterable, Codable, Sendable { case quiet, crisp, trackpad }
    public enum Typing: String, CaseIterable, Codable, Sendable { case felt, walnut, laptop, typewriter }

    public var motion: Motion = .bass
    public var click: Click = .quiet
    public var typing: Typing = .walnut
    public static let feltStrokeGain = 0.69
    public static let defaultMotionVolume = 0.55
    public static let defaultClickVolume = 0.40
    public static let defaultTypingVolume = 0.45

    public var motionVolume = defaultMotionVolume {
        didSet { motionVolume = Self.clamp(motionVolume, fallback: Self.defaultMotionVolume) }
    }
    public var clickVolume = defaultClickVolume {
        didSet { clickVolume = Self.clamp(clickVolume, fallback: Self.defaultClickVolume) }
    }
    public var typingVolume = defaultTypingVolume {
        didSet { typingVolume = Self.clamp(typingVolume, fallback: Self.defaultTypingVolume) }
    }

    public init() {}

    public init(volume: Double) {
        self.init()
        motionVolume = Self.clamp(volume, fallback: motionVolume)
        clickVolume = Self.clamp(volume, fallback: clickVolume)
        typingVolume = Self.clamp(volume, fallback: typingVolume)
    }

    private static func clamp(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : fallback
    }

    private enum CodingKeys: String, CodingKey {
        case motion, click, typing, motionVolume, clickVolume, typingVolume
    }

    public init(from decoder: any Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // An unfamiliar voice should never make an entire recording unreadable.
        motion = (try? values.decode(Motion.self, forKey: .motion)) ?? motion
        click = (try? values.decode(Click.self, forKey: .click)) ?? click
        typing = (try? values.decode(Typing.self, forKey: .typing)) ?? typing
        func level(_ key: CodingKeys, fallback: Double) throws -> Double {
            let value = try values.decodeIfPresent(Double.self, forKey: key) ?? fallback
            return Self.clamp(value, fallback: fallback)
        }
        motionVolume = try level(.motionVolume, fallback: motionVolume)
        clickVolume = try level(.clickVolume, fallback: clickVolume)
        typingVolume = try level(.typingVolume, fallback: typingVolume)
    }
}
