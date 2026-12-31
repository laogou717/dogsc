import Foundation

public enum CameraShape: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case square = "方形"
    case horizontal = "横向"
    case vertical = "纵向"
    case original = "原始比例"
    case circle = "圆形"

    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case "圆角矩形": self = .horizontal
        case "连续圆角": self = .square
        default: self = CameraShape(rawValue: value) ?? .square
        }
    }
}

public struct AudioStyle: Codable, Equatable, Sendable {
    public var matchExportLoudness = false
    public var motionSounds = false
    public var clickSounds = false
    public var typingSounds = false
    public var soundMix = InteractionSoundMix()

    public var isSystemMuted: Bool
    public var isMicrophoneMuted: Bool
    public var systemVolume: Double {
        didSet { systemVolume = min(max(systemVolume, 0), 1) }
    }
    public var microphoneVolume: Double {
        didSet { microphoneVolume = min(max(microphoneVolume, 0), 1) }
    }

    public init(
        systemVolume: Double = 0.82,
        microphoneVolume: Double = 0.9,
        isSystemMuted: Bool = false,
        isMicrophoneMuted: Bool = false
    ) {
        self.systemVolume = min(max(systemVolume, 0), 1)
        self.microphoneVolume = min(max(microphoneVolume, 0), 1)
        self.isSystemMuted = isSystemMuted
        self.isMicrophoneMuted = isMicrophoneMuted
    }

    private enum CodingKeys: String, CodingKey {
        case systemVolume, microphoneVolume, isSystemMuted, isMicrophoneMuted
        case matchExportLoudness, motionSounds, clickSounds, typingSounds, interactionVolume, soundMix
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            systemVolume: try container.decodeIfPresent(Double.self, forKey: .systemVolume) ?? 0.82,
            microphoneVolume: try container.decodeIfPresent(Double.self, forKey: .microphoneVolume) ?? 0.9,
            isSystemMuted: try container.decodeIfPresent(Bool.self, forKey: .isSystemMuted) ?? false,
            isMicrophoneMuted: try container.decodeIfPresent(Bool.self, forKey: .isMicrophoneMuted) ?? false
        )
        matchExportLoudness = try container.decodeIfPresent(Bool.self, forKey: .matchExportLoudness) ?? false
        motionSounds = try container.decodeIfPresent(Bool.self, forKey: .motionSounds) ?? false
        clickSounds = try container.decodeIfPresent(Bool.self, forKey: .clickSounds) ?? false
        typingSounds = try container.decodeIfPresent(Bool.self, forKey: .typingSounds) ?? false
        if let saved = try container.decodeIfPresent(InteractionSoundMix.self, forKey: .soundMix) {
            soundMix = saved
        } else {
            if let savedVolume = try container.decodeIfPresent(Double.self, forKey: .interactionVolume) {
                soundMix = InteractionSoundMix(volume: savedVolume)
            } else {
                if motionSounds { soundMix.motionVolume = 0.32 }
                if clickSounds { soundMix.clickVolume = 0.32 }
                if typingSounds { soundMix.typingVolume = 0.32 }
            }
            if motionSounds { soundMix.motion = .original }
            if typingSounds {
                soundMix.typing = .felt
                soundMix.typingVolume *= 0.28 / InteractionSoundMix.feltStrokeGain
            }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(systemVolume, forKey: .systemVolume)
        try container.encode(microphoneVolume, forKey: .microphoneVolume)
        try container.encode(isSystemMuted, forKey: .isSystemMuted)
        try container.encode(isMicrophoneMuted, forKey: .isMicrophoneMuted)
        if matchExportLoudness { try container.encode(true, forKey: .matchExportLoudness) }
        if motionSounds { try container.encode(true, forKey: .motionSounds) }
        if clickSounds { try container.encode(true, forKey: .clickSounds) }
        if typingSounds { try container.encode(true, forKey: .typingSounds) }
        if motionSounds || clickSounds || typingSounds || soundMix != InteractionSoundMix() {
            try container.encode(soundMix, forKey: .soundMix)
        }
    }
}

public struct CameraStyle: Codable, Equatable, Sendable {
    public var isFullscreen: Bool = false
    public var shape: CameraShape
    public var position: NormalizedPoint
    public var size: Double
    public var borderWidth: Double
    public var shadowStrength: Double
    public var roundness: Double
    public var isMirrored: Bool
    public var isHidden: Bool
    public var scaleDuringZoom: Double
    public var contentPosition: NormalizedPoint
    public var contentScale: Double
    public var beauty: CameraBeautySettings

    public init(
        shape: CameraShape = .square,
        position: NormalizedPoint = NormalizedPoint(x: 0.96, y: 0.47),
        size: Double = 0.29,
        borderWidth: Double = 3,
        shadowStrength: Double = 0.25,
        roundness: Double = 0.5,
        isMirrored: Bool = true,
        isHidden: Bool = false,
        scaleDuringZoom: Double = 0.7,
        contentPosition: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5),
        contentScale: Double = 1,
        beauty: CameraBeautySettings = CameraBeautySettings()
    ) {
        self.shape = shape
        self.position = position
        self.size = size
        self.borderWidth = borderWidth
        self.shadowStrength = shadowStrength
        self.roundness = roundness
        self.isMirrored = isMirrored
        self.isHidden = isHidden
        self.scaleDuringZoom = scaleDuringZoom
        self.contentPosition = contentPosition
        self.contentScale = contentScale
        self.beauty = beauty
    }

    private enum CodingKeys: String, CodingKey {
        case isFullscreen, shape, position, size, borderWidth, shadowStrength
        case roundness, isMirrored, isHidden, scaleDuringZoom
        case contentPosition, contentScale, beauty
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isFullscreen = try container.decodeIfPresent(Bool.self, forKey: .isFullscreen) ?? false
        shape = try container.decodeIfPresent(CameraShape.self, forKey: .shape) ?? .square
        position = try container.decodeIfPresent(NormalizedPoint.self, forKey: .position)
            ?? NormalizedPoint(x: 0.96, y: 0.47)
        size = try container.decodeIfPresent(Double.self, forKey: .size) ?? 0.29
        borderWidth = try container.decodeIfPresent(Double.self, forKey: .borderWidth) ?? 3
        shadowStrength = try container.decodeIfPresent(Double.self, forKey: .shadowStrength) ?? 0.25
        roundness = try container.decodeIfPresent(Double.self, forKey: .roundness) ?? 0.5
        isMirrored = try container.decodeIfPresent(Bool.self, forKey: .isMirrored) ?? true
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        scaleDuringZoom = try container.decodeIfPresent(Double.self, forKey: .scaleDuringZoom) ?? 0.7
        contentPosition = try container.decodeIfPresent(
            NormalizedPoint.self,
            forKey: .contentPosition
        ) ?? NormalizedPoint(x: 0.5, y: 0.5)
        contentScale = try container.decodeIfPresent(Double.self, forKey: .contentScale) ?? 1
        beauty = try container.decodeIfPresent(CameraBeautySettings.self, forKey: .beauty) ?? CameraBeautySettings()
    }
}
