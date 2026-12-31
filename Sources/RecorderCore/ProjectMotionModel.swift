import Foundation

public enum ScreenMotionStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case focused = "聚焦"
    case smooth = "平滑"

    public var id: String { rawValue }
}

public struct MotionStyle: Codable, Equatable, Sendable {
    public var screen: ScreenMotionStyle
    public var cursor: CursorMotionStyle
    public var screenSpringMass: Double
    public var screenSpringStiffness: Double
    public var screenSpringDamping: Double
    public var cursorSpringMass: Double
    public var cursorSpringStiffness: Double
    public var cursorSpringDamping: Double
    public var defaultZoomEasing: ZoomEasingPreset
    public var defaultZoomTransitionDuration: TimeInterval
    public var defaultZoomScale: Double?
    public var defaultScreenMotion: ScreenMotionCreationStyle?
    private var storedLens: RecordingLens?
    public var lens: RecordingLens {
        get { storedLens ?? RecordingLens() }
        set { storedLens = newValue == RecordingLens() ? nil : newValue }
    }

    public init(
        screen: ScreenMotionStyle = .focused,
        cursor: CursorMotionStyle = .smooth,
        screenSpringMass: Double = 2.4,
        screenSpringStiffness: Double = 210,
        screenSpringDamping: Double = 42,
        cursorSpringMass: Double = 2.8,
        cursorSpringStiffness: Double = 450,
        cursorSpringDamping: Double = 66,
        defaultZoomEasing: ZoomEasingPreset = .spring,
        defaultZoomTransitionDuration: TimeInterval = 0.7,
        defaultZoomScale: Double? = nil,
        defaultScreenMotion: ScreenMotionCreationStyle? = nil,
        lens: RecordingLens = RecordingLens()
    ) {
        self.screen = screen
        self.cursor = cursor
        self.screenSpringMass = screenSpringMass
        self.screenSpringStiffness = screenSpringStiffness
        self.screenSpringDamping = screenSpringDamping
        self.cursorSpringMass = cursorSpringMass
        self.cursorSpringStiffness = cursorSpringStiffness
        self.cursorSpringDamping = cursorSpringDamping
        self.defaultZoomEasing = defaultZoomEasing
        self.defaultZoomTransitionDuration = min(max(defaultZoomTransitionDuration, 0), 5)
        self.defaultZoomScale = defaultZoomScale
        self.defaultScreenMotion = defaultScreenMotion
        self.storedLens = lens == RecordingLens() ? nil : lens
    }

    private enum CodingKeys: String, CodingKey {
        case screen, cursor
        case screenSpringMass, screenSpringStiffness, screenSpringDamping
        case cursorSpringMass, cursorSpringStiffness, cursorSpringDamping
        case defaultZoomEasing, defaultZoomTransitionDuration, defaultZoomScale, defaultScreenMotion
        case storedLens = "lens"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            screen: try container.decodeIfPresent(ScreenMotionStyle.self, forKey: .screen) ?? .focused,
            cursor: try container.decodeIfPresent(CursorMotionStyle.self, forKey: .cursor) ?? .smooth,
            screenSpringMass: try container.decodeIfPresent(Double.self, forKey: .screenSpringMass) ?? 2.4,
            screenSpringStiffness: try container.decodeIfPresent(Double.self, forKey: .screenSpringStiffness) ?? 210,
            screenSpringDamping: try container.decodeIfPresent(Double.self, forKey: .screenSpringDamping) ?? 42,
            cursorSpringMass: try container.decodeIfPresent(Double.self, forKey: .cursorSpringMass) ?? 2.8,
            cursorSpringStiffness: try container.decodeIfPresent(Double.self, forKey: .cursorSpringStiffness) ?? 450,
            cursorSpringDamping: try container.decodeIfPresent(Double.self, forKey: .cursorSpringDamping) ?? 66,
            defaultZoomEasing: try container.decodeIfPresent(ZoomEasingPreset.self, forKey: .defaultZoomEasing) ?? .spring,
            defaultZoomTransitionDuration: try container.decodeIfPresent(
                TimeInterval.self,
                forKey: .defaultZoomTransitionDuration
            ) ?? 0.7,
            defaultZoomScale: try container.decodeIfPresent(Double.self, forKey: .defaultZoomScale),
            defaultScreenMotion: try container.decodeIfPresent(ScreenMotionCreationStyle.self, forKey: .defaultScreenMotion),
            lens: try container.decodeIfPresent(RecordingLens.self, forKey: .storedLens) ?? RecordingLens()
        )
    }
}
