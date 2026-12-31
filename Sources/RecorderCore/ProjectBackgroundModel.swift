import Foundation

public enum BackgroundPatternPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case obsidianGrid = "黑曜石网格"
    case engineeringWhiteGrid = "工程白网格"
    case midnightDots = "暗夜星阵"
    case architecturalDots = "建筑极简点"
    case isometricMesh = "立体等角网"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .obsidianGrid: "深色网格"
        case .engineeringWhiteGrid: "浅色网格"
        case .midnightDots: "深色点阵"
        case .architecturalDots: "浅色点阵"
        case .isometricMesh: "等角网格"
        }
    }
}

public enum DynamicBackgroundPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case cyberDriftGrid = "赛博微流网格"
    case starfieldDots = "星辉漫步点阵"
    case auroraFluid = "极光流体星云"

    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        if rawValue == "旋转十字星阵" {
            self = .cyberDriftGrid
            return
        }
        guard let preset = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "Unsupported dynamic background preset: \(rawValue)"
            )
        }
        self = preset
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var displayName: String {
        switch self {
        case .cyberDriftGrid: "流动网格"
        case .starfieldDots: "流动点阵"
        case .auroraFluid: "流体渐变"
        }
    }
}

public enum BackgroundSource: Codable, Equatable, Sendable {
    case pattern(BackgroundPatternPreset)
    case dynamicFlow(DynamicBackgroundPreset)
    case projectImage(relativePath: String)
    case systemImage(absolutePath: String)
    case projectVideo(relativePath: String)
    case systemVideo(absolutePath: String)

    public static let safeFallback = BackgroundSource.pattern(.obsidianGrid)

    public var isImage: Bool {
        switch self {
        case .projectImage, .systemImage:
            return true
        case .pattern, .dynamicFlow, .projectVideo, .systemVideo:
            return false
        }
    }

    public var isVideo: Bool {
        switch self {
        case .projectVideo, .systemVideo:
            return true
        case .pattern, .dynamicFlow, .projectImage, .systemImage:
            return false
        }
    }

    public var usesWallpaperMedia: Bool { isImage || isVideo }

    private enum Kind: String, Codable {
        case pattern
        case dynamicFlow
        case projectImage
        case systemImage
        case projectVideo
        case systemVideo
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case patternPreset
        case dynamicPreset
        case relativePath
        case absolutePath
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .pattern:
            self = .pattern(
                try container.decode(BackgroundPatternPreset.self, forKey: .patternPreset)
            )
        case .dynamicFlow:
            self = .dynamicFlow(
                try container.decode(DynamicBackgroundPreset.self, forKey: .dynamicPreset)
            )
        case .projectImage:
            self = .projectImage(
                relativePath: try container.decode(String.self, forKey: .relativePath)
            )
        case .systemImage:
            self = .systemImage(
                absolutePath: try container.decode(String.self, forKey: .absolutePath)
            )
        case .projectVideo:
            self = .projectVideo(
                relativePath: try container.decode(String.self, forKey: .relativePath)
            )
        case .systemVideo:
            self = .systemVideo(
                absolutePath: try container.decode(String.self, forKey: .absolutePath)
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .pattern(preset):
            try container.encode(Kind.pattern, forKey: .kind)
            try container.encode(preset, forKey: .patternPreset)
        case let .dynamicFlow(preset):
            try container.encode(Kind.dynamicFlow, forKey: .kind)
            try container.encode(preset, forKey: .dynamicPreset)
        case let .projectImage(relativePath):
            try container.encode(Kind.projectImage, forKey: .kind)
            try container.encode(relativePath, forKey: .relativePath)
        case let .systemImage(absolutePath):
            try container.encode(Kind.systemImage, forKey: .kind)
            try container.encode(absolutePath, forKey: .absolutePath)
        case let .projectVideo(relativePath):
            try container.encode(Kind.projectVideo, forKey: .kind)
            try container.encode(relativePath, forKey: .relativePath)
        case let .systemVideo(absolutePath):
            try container.encode(Kind.systemVideo, forKey: .kind)
            try container.encode(absolutePath, forKey: .absolutePath)
        }
    }
}
