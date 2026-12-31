import Foundation

public enum CursorMotionStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case smooth = "平滑"
    case glide = "灵动"
    case medium = "适中"
    case rapid = "快速"
    case none = "无"

    public var id: String { rawValue }
}

public enum CursorAppearance: String, CaseIterable, Codable, Identifiable, Sendable {
    case arrow = "系统箭头"
    case pointingHand = "指向手势"
    case crosshair = "十字准星"
    case hidden = "隐藏"

    public var id: String { rawValue }
}

public struct CursorAssetID: RawRepresentable, Codable, Hashable, Identifiable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var id: String { rawValue }

    public static let systemArrow = CursorAssetID(rawValue: "system.arrow")
    public static let automatic = CursorAssetID(rawValue: "system.automatic")
    public static let systemPointingHand = CursorAssetID(rawValue: "system.pointing-hand")
    public static let systemCrosshair = CursorAssetID(rawValue: "system.crosshair")
    public static let systemIBeam = CursorAssetID(rawValue: "system.ibeam")
    public static let systemOpenHand = CursorAssetID(rawValue: "system.open-hand")
    public static let systemClosedHand = CursorAssetID(rawValue: "system.closed-hand")
    public static let systemNotAllowed = CursorAssetID(rawValue: "system.not-allowed")
    public static let touchDot = CursorAssetID(rawValue: "system.touch-dot")
    public static let roundedArrow = CursorAssetID(rawValue: "dogsc.rounded-arrow")
    public static let hidden = CursorAssetID(rawValue: "system.hidden")

    public static let roundedArrowWhite = CursorAssetID(rawValue: "dogsc.rounded-arrow.white")
    public var isRoundedArrow: Bool { self == .roundedArrow || self == .roundedArrowWhite }
    public var isIllustrated: Bool { isRoundedArrow || rawValue.hasPrefix("dogsc.ink.") }
    public static let contextualRoles: [Self] = [
        .systemPointingHand, .systemIBeam, .systemOpenHand, .systemClosedHand, .systemCrosshair, .systemNotAllowed
    ]

    public func resolving(recorded: Self?) -> Self {
        if self == .automatic { return recorded ?? .systemArrow }
        guard isIllustrated, let recorded, Self.contextualRoles.contains(recorded) else { return self }
        return Self(rawValue: "dogsc.role." + rawValue + "." + recorded.rawValue)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum CursorClickEffectStyle: String, Codable, CaseIterable, Sendable {
    case ripple = "ripple"
    case glow = "glow"
    case pulse = "pulse"
    case burst = "burst"
    case none = "none"

    public var displayName: String {
        switch self {
        case .ripple: return "涟漪扩散"
        case .glow: return "柔和光晕"
        case .pulse: return "弹性双环"
        case .burst: return "聚焦微闪"
        case .none: return "无效果"
        }
    }

    public var duration: Double {
        switch self {
        case .ripple: return 0.36
        case .glow: return 0.32
        case .pulse: return 0.38
        case .burst: return 0.22
        case .none: return 0.0
        }
    }
}

public struct CursorStyle: Codable, Equatable, Sendable {
    public static let recordingSize = 1.3
    static let legacySize = 1.25

    public var assetID: CursorAssetID {
        didSet { if assetID != .hidden { hiddenStyle = nil } }
    }

    private var hiddenStyle: CursorAssetID?
    public var isVisible: Bool {
        get { assetID != .hidden }
        set {
            guard isVisible != newValue else { return }
            if newValue {
                assetID = hiddenStyle ?? .automatic
            } else {
                hiddenStyle = assetID
                assetID = .hidden
            }
        }
    }

    public var size: Double
    public var hideWhenIdle: Bool
    public var idleDelay: Double
    public var clickEffectStyle: CursorClickEffectStyle
    public var clickColor: HexColor?
    public var clickOpacity: Double
    public var clickScale: Double
    public var motionTiltStrength: Double
    public var pressesOnClick: Bool

    public var showsClickEffect: Bool {
        get { clickEffectStyle != .none }
        set {
            if !newValue {
                clickEffectStyle = .none
            } else if clickEffectStyle == .none {
                clickEffectStyle = .ripple
            }
        }
    }

    public init(
        assetID: CursorAssetID = .automatic,
        size: Double = CursorStyle.recordingSize,
        hideWhenIdle: Bool = false,
        idleDelay: Double = 1.2,
        clickEffectStyle: CursorClickEffectStyle = .ripple,
        clickColor: HexColor? = nil,
        clickOpacity: Double = 0.8,
        clickScale: Double = 1.0,
        motionTiltStrength: Double = 2.0,
        pressesOnClick: Bool = true
    ) {
        self.assetID = assetID.rawValue.isEmpty ? .systemArrow : assetID
        self.size = min(max(size, 0.25), 6)
        self.hideWhenIdle = hideWhenIdle
        self.idleDelay = min(max(idleDelay, 0.2), 8)
        self.clickEffectStyle = clickEffectStyle
        self.clickColor = clickColor
        self.clickOpacity = min(max(clickOpacity, 0.05), 1.0)
        self.clickScale = min(max(clickScale, 0.4), 3.0)
        self.motionTiltStrength = min(max(motionTiltStrength, 2), 4)
        self.pressesOnClick = pressesOnClick
    }

    private enum CodingKeys: String, CodingKey {
        case assetID, hiddenStyle, appearance, size, hideWhenIdle, idleDelay
        case showsClickEffect, clickEffectStyle, clickColor, clickOpacity, clickScale
        case motionTiltStrength, pressesOnClick
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedAssetID = try container.decodeIfPresent(CursorAssetID.self, forKey: .assetID)
        let legacyAppearance = try container.decodeIfPresent(
            CursorAppearance.self,
            forKey: .appearance
        )
        let decodedStyle = try container.decodeIfPresent(
            CursorClickEffectStyle.self,
            forKey: .clickEffectStyle
        )
        let legacyShowsClickEffect = try container.decodeIfPresent(
            Bool.self,
            forKey: .showsClickEffect
        )
        let effectiveStyle: CursorClickEffectStyle
        if let decodedStyle {
            effectiveStyle = decodedStyle
        } else if let legacyShowsClickEffect {
            effectiveStyle = legacyShowsClickEffect ? .ripple : .none
        } else {
            effectiveStyle = .ripple
        }
        self.init(
            assetID: decodedAssetID ?? Self.assetID(for: legacyAppearance ?? .arrow),
            size: try container.decodeIfPresent(Double.self, forKey: .size) ?? Self.legacySize,
            hideWhenIdle: try container.decodeIfPresent(Bool.self, forKey: .hideWhenIdle) ?? false,
            idleDelay: try container.decodeIfPresent(Double.self, forKey: .idleDelay) ?? 1.2,
            clickEffectStyle: effectiveStyle,
            clickColor: try container.decodeIfPresent(HexColor.self, forKey: .clickColor),
            clickOpacity: try container.decodeIfPresent(Double.self, forKey: .clickOpacity) ?? 0.8,
            clickScale: try container.decodeIfPresent(Double.self, forKey: .clickScale) ?? 1.0,
            motionTiltStrength: try container.decodeIfPresent(
                Double.self,
                forKey: .motionTiltStrength
            ) ?? 2.0,
            pressesOnClick: try container.decodeIfPresent(
                Bool.self,
                forKey: .pressesOnClick
            ) ?? true
        )
        if assetID == .hidden, let prior = try container.decodeIfPresent(CursorAssetID.self, forKey: .hiddenStyle),
           prior != .hidden, !prior.rawValue.isEmpty {
            hiddenStyle = prior
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(assetID, forKey: .assetID)
        try container.encodeIfPresent(hiddenStyle, forKey: .hiddenStyle)
        if motionTiltStrength != 2 { try container.encode(motionTiltStrength, forKey: .motionTiltStrength) }
        try container.encode(size, forKey: .size)
        try container.encode(hideWhenIdle, forKey: .hideWhenIdle)
        try container.encode(idleDelay, forKey: .idleDelay)
        try container.encode(showsClickEffect, forKey: .showsClickEffect)
        try container.encode(clickEffectStyle, forKey: .clickEffectStyle)
        try container.encodeIfPresent(clickColor, forKey: .clickColor)
        try container.encode(clickOpacity, forKey: .clickOpacity)
        try container.encode(clickScale, forKey: .clickScale)
        try container.encode(pressesOnClick, forKey: .pressesOnClick)
    }

    private static func assetID(for appearance: CursorAppearance) -> CursorAssetID {
        switch appearance {
        case .arrow: return .systemArrow
        case .pointingHand: return .systemPointingHand
        case .crosshair: return .systemCrosshair
        case .hidden: return .hidden
        }
    }
}
