import Foundation

public enum CanvasAspectRatio: String, CaseIterable, Codable, Identifiable, Sendable {
    case adaptive = "适应"
    case landscape = "16:9"
    case standard = "4:3"
    case portrait = "9:16"
    case square = "1:1"
    case standardPortrait = "3:4"
    case cinema = "2.39:1"
    case cinemaPortrait = "1:2.39"
    case custom = "自定义"

    public var id: String { rawValue }
}

public enum CanvasResolution: String, CaseIterable, Codable, Identifiable, Sendable {
    case source = "原始素材"
    case fullHD = "1080p"
    case quadHD = "1440p"
    case ultraHD = "4K"

    public var id: String { rawValue }

    fileprivate var presetEdges: (short: Int, long: Int)? {
        switch self {
        case .source: return nil
        case .fullHD: return (1_080, 1_920)
        case .quadHD: return (1_440, 2_560)
        case .ultraHD: return (2_160, 3_840)
        }
    }
}

public enum ScreenFrameStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case none
    case windowLight
    case windowDark
    case browserLight
    case browserDark
    case devicePhone
    case deviceTablet
    case devicePhonePortrait
    case devicePhoneLandscape
    case deviceTabletPortrait
    case deviceTabletLandscape

    public static let allCases: [ScreenFrameStyle] = [
        .none, .windowLight, .windowDark, .browserLight, .browserDark,
        .devicePhone, .deviceTablet,
    ]

    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case Self.none.rawValue: self = .none
        case Self.windowLight.rawValue: self = .windowLight
        case Self.windowDark.rawValue: self = .windowDark
        case Self.browserLight.rawValue: self = .browserLight
        case Self.browserDark.rawValue: self = .browserDark
        case "paperWhite", "graphite": self = .none
        case Self.devicePhone.rawValue: self = .devicePhone
        case Self.deviceTablet.rawValue: self = .deviceTablet
        case Self.devicePhonePortrait.rawValue: self = .devicePhonePortrait
        case Self.devicePhoneLandscape.rawValue: self = .devicePhoneLandscape
        case Self.deviceTabletPortrait.rawValue: self = .deviceTabletPortrait
        case Self.deviceTabletLandscape.rawValue: self = .deviceTabletLandscape
        case "cyberNeon", "titaniumBevel", "studioRim": self = .windowDark
        case "frostedGlass", "vintageMac", "galleryArt": self = .windowLight
        default:
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "Unsupported screen frame style: \(rawValue)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var defaultOuterCornerRadius: Double { defaults.outerRadius }
    public var defaultContentCornerRadius: Double { defaults.contentRadius }

    public var isDeviceFrame: Bool {
        switch self {
        case .devicePhone, .deviceTablet, .devicePhonePortrait,
             .devicePhoneLandscape, .deviceTabletPortrait,
             .deviceTabletLandscape: true
        case .none, .windowLight, .windowDark, .browserLight, .browserDark: false
        }
    }

    public var isBrowserFrame: Bool {
        self == .browserLight || self == .browserDark
    }

    public var isWindowFrame: Bool {
        self == .windowLight || self == .windowDark
    }
}

public struct NormalizedCrop: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let full = NormalizedCrop()

    public var left: Double { x }
    public var top: Double { y }
    public var right: Double { 1 - x - width }
    public var bottom: Double { 1 - y - height }

    public func clamped(minimumSize: Double = 0.02) -> NormalizedCrop {
        let minimum = min(max(minimumSize, 0.001), 1)
        let safeX = min(max(x, 0), 1 - minimum)
        let safeY = min(max(y, 0), 1 - minimum)
        return NormalizedCrop(
            x: safeX,
            y: safeY,
            width: min(max(width, minimum), 1 - safeX),
            height: min(max(height, minimum), 1 - safeY)
        )
    }

    public static func fromEdges(
        left: Double,
        right: Double,
        top: Double,
        bottom: Double,
        minimumSize: Double = 0.02
    ) -> NormalizedCrop {
        let minimum = min(max(minimumSize, 0.001), 1)
        let safeLeft = min(max(left, 0), 1 - minimum)
        let safeTop = min(max(top, 0), 1 - minimum)
        let safeRight = min(max(right, 0), 1 - safeLeft - minimum)
        let safeBottom = min(max(bottom, 0), 1 - safeTop - minimum)
        return NormalizedCrop(
            x: safeLeft,
            y: safeTop,
            width: 1 - safeLeft - safeRight,
            height: 1 - safeTop - safeBottom
        )
    }
}

public struct CanvasStyle: Codable, Equatable, Sendable {
    public var aspectRatio: CanvasAspectRatio
    public var customAspectRatio: CanvasCustomAspectRatio
    public var backgroundSource: BackgroundSource
    public var padding: Double
    public var contentScale: Double
    public var contentPosition: NormalizedPoint
    public var crop: NormalizedCrop
    public var cornerRadius: Double
    public var borderWidth: Double
    public var borderColor: HexColor
    public var shadowStrength: Double
    public var backgroundBlur: Double
    public var insetOpacity: Double
    public var screenFrame: ScreenFrameStyle
    public var screenFrameScale: Double
    public var screenFrameToolbarScale: Double
    public var screenFrameOuterCornerRadius: Double?
    public var screenFrameContentCornerRadius: Double?
    public var screenFrameTitle: String
    public var screenFrameBrowserAddress: String
    public var patternScale: Double
    public var patternOpacity: Double

    public init(
        aspectRatio: CanvasAspectRatio = .adaptive,
        customAspectRatio: CanvasCustomAspectRatio = .init(),
        backgroundSource: BackgroundSource = .safeFallback,
        padding: Double = 100,
        contentScale: Double = 1,
        contentPosition: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5),
        crop: NormalizedCrop = .full,
        cornerRadius: Double = 24,
        borderWidth: Double = 0,
        borderColor: HexColor = .white,
        shadowStrength: Double = 0.28,
        backgroundBlur: Double = 0,
        insetOpacity: Double = 0.125,
        screenFrame: ScreenFrameStyle = .none,
        screenFrameScale: Double = 1,
        screenFrameToolbarScale: Double = 1,
        screenFrameOuterCornerRadius: Double? = nil,
        screenFrameContentCornerRadius: Double? = nil,
        screenFrameTitle: String = "",
        screenFrameBrowserAddress: String = "",
        patternScale: Double = 1,
        patternOpacity: Double = 1
    ) {
        self.aspectRatio = aspectRatio
        self.customAspectRatio = customAspectRatio
        self.backgroundSource = backgroundSource
        self.padding = padding
        self.contentScale = contentScale
        self.contentPosition = contentPosition
        self.crop = crop.clamped()
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.borderColor = borderColor
        self.shadowStrength = shadowStrength
        self.backgroundBlur = backgroundBlur
        self.insetOpacity = insetOpacity
        self.screenFrame = screenFrame
        self.screenFrameScale = min(max(screenFrameScale, 0.6), 1.6)
        self.screenFrameToolbarScale = min(max(screenFrameToolbarScale, 0.65), 1.6)
        self.screenFrameOuterCornerRadius = screenFrameOuterCornerRadius.map {
            min(max($0, 0), 160)
        }
        self.screenFrameContentCornerRadius = screenFrameContentCornerRadius.map {
            min(max($0, 0), 160)
        }
        self.screenFrameTitle = String(screenFrameTitle.prefix(120))
        self.screenFrameBrowserAddress = String(screenFrameBrowserAddress.prefix(240))
        self.patternScale = min(max(patternScale, 0.4), 6.0)
        self.patternOpacity = min(max(patternOpacity, 0.0), 1.0)
    }

    private enum CodingKeys: String, CodingKey {
        case aspectRatio
        case customAspectRatio
        case backgroundSource
        case padding
        case contentScale
        case contentPosition
        case crop
        case cornerRadius
        case borderWidth
        case borderHex
        case shadowStrength
        case backgroundBlur
        case insetOpacity
        case screenFrame
        case screenFrameScale
        case screenFrameToolbarScale
        case screenFrameOuterCornerRadius
        case screenFrameContentCornerRadius
        case screenFrameTitle
        case screenFrameBrowserAddress
        case patternScale
        case patternOpacity
    }

    public init(from decoder: any Decoder) throws {
        try self.init(
            from: decoder,
            projectSchemaVersion: ProjectSchema.minimumSupportedVersion
        )
    }

    init(from decoder: any Decoder, projectSchemaVersion: Int) throws {
        _ = projectSchemaVersion
        let container = try decoder.container(keyedBy: CodingKeys.self)
        aspectRatio = try container.decodeIfPresent(CanvasAspectRatio.self, forKey: .aspectRatio) ?? .adaptive
        customAspectRatio = try container.decodeIfPresent(CanvasCustomAspectRatio.self, forKey: .customAspectRatio) ?? .init()
        backgroundSource = try container.decodeIfPresent(
            BackgroundSource.self,
            forKey: .backgroundSource
        ) ?? .safeFallback
        padding = try container.decodeIfPresent(Double.self, forKey: .padding) ?? 100
        contentScale = try container.decodeIfPresent(Double.self, forKey: .contentScale) ?? 1
        contentPosition = try container.decodeIfPresent(NormalizedPoint.self, forKey: .contentPosition)
            ?? NormalizedPoint(x: 0.5, y: 0.5)
        crop = try container.decodeIfPresent(NormalizedCrop.self, forKey: .crop)?.clamped() ?? .full
        cornerRadius = try container.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 24
        borderWidth = try container.decodeIfPresent(Double.self, forKey: .borderWidth) ?? 0
        borderColor = try container.decodeIfPresent(HexColor.self, forKey: .borderHex) ?? .white
        shadowStrength = try container.decodeIfPresent(Double.self, forKey: .shadowStrength) ?? 0.28
        backgroundBlur = try container.decodeIfPresent(Double.self, forKey: .backgroundBlur) ?? 0
        insetOpacity = try container.decodeIfPresent(Double.self, forKey: .insetOpacity) ?? 0.125
        screenFrame = try container.decodeIfPresent(ScreenFrameStyle.self, forKey: .screenFrame)
            ?? .none
        screenFrameScale = min(max(
            try container.decodeIfPresent(Double.self, forKey: .screenFrameScale) ?? 1,
            0.6
        ), 1.6)
        screenFrameToolbarScale = min(max(
            try container.decodeIfPresent(Double.self, forKey: .screenFrameToolbarScale) ?? 1,
            0.65
        ), 1.6)
        screenFrameOuterCornerRadius = try container.decodeIfPresent(
            Double.self,
            forKey: .screenFrameOuterCornerRadius
        ).map { min(max($0, 0), 160) }
        screenFrameContentCornerRadius = try container.decodeIfPresent(
            Double.self,
            forKey: .screenFrameContentCornerRadius
        ).map { min(max($0, 0), 160) }
        screenFrameTitle = String((try container.decodeIfPresent(
            String.self,
            forKey: .screenFrameTitle
        ) ?? "").prefix(120))
        screenFrameBrowserAddress = String((try container.decodeIfPresent(
            String.self,
            forKey: .screenFrameBrowserAddress
        ) ?? "").prefix(240))
        patternScale = min(max(
            try container.decodeIfPresent(Double.self, forKey: .patternScale) ?? 1,
            0.4
        ), 6.0)
        patternOpacity = min(max(
            try container.decodeIfPresent(Double.self, forKey: .patternOpacity) ?? 1,
            0.0
        ), 1.0)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(aspectRatio, forKey: .aspectRatio)
        try container.encode(customAspectRatio, forKey: .customAspectRatio)
        try container.encode(backgroundSource, forKey: .backgroundSource)
        try container.encode(padding, forKey: .padding)
        try container.encode(contentScale, forKey: .contentScale)
        try container.encode(contentPosition, forKey: .contentPosition)
        try container.encode(crop.clamped(), forKey: .crop)
        try container.encode(cornerRadius, forKey: .cornerRadius)
        try container.encode(borderWidth, forKey: .borderWidth)
        try container.encode(borderColor, forKey: .borderHex)
        try container.encode(shadowStrength, forKey: .shadowStrength)
        try container.encode(backgroundBlur, forKey: .backgroundBlur)
        try container.encode(insetOpacity, forKey: .insetOpacity)
        try container.encode(screenFrame, forKey: .screenFrame)
        try container.encode(screenFrameScale, forKey: .screenFrameScale)
        try container.encode(screenFrameToolbarScale, forKey: .screenFrameToolbarScale)
        try container.encodeIfPresent(
            screenFrameOuterCornerRadius,
            forKey: .screenFrameOuterCornerRadius
        )
        try container.encodeIfPresent(
            screenFrameContentCornerRadius,
            forKey: .screenFrameContentCornerRadius
        )
        try container.encode(screenFrameTitle, forKey: .screenFrameTitle)
        try container.encode(screenFrameBrowserAddress, forKey: .screenFrameBrowserAddress)
        try container.encode(patternScale, forKey: .patternScale)
        try container.encode(patternOpacity, forKey: .patternOpacity)
    }

}

public struct CanvasDimensions: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public extension CanvasStyle {
    func pixelDimensions(
        resolution: CanvasResolution,
        sourceAspectRatio: Double? = nil,
        sourcePixelSize: CanvasDimensions? = nil
    ) -> CanvasDimensions {
        if resolution == .source {
            return sourcePixelDimensions(sourcePixelSize)
        }
        guard let preset = resolution.presetEdges else {
            return sourcePixelDimensions(sourcePixelSize)
        }
        let shortEdge = preset.short
        switch aspectRatio {
        case .adaptive:
            let ratio = min(max(sourceAspectRatio ?? (16.0 / 9.0), 0.2), 5)
            let longEdge = preset.long
            if ratio >= 1 {
                return CanvasDimensions(
                    width: even(longEdge),
                    height: even(Double(longEdge) / ratio)
                )
            }
            return CanvasDimensions(
                width: even(Double(longEdge) * ratio),
                height: even(longEdge)
            )
        case .landscape:
            return CanvasDimensions(width: shortEdge * 16 / 9, height: shortEdge)
        case .standard:
            return CanvasDimensions(width: shortEdge * 4 / 3, height: shortEdge)
        case .portrait:
            return CanvasDimensions(width: shortEdge, height: shortEdge * 16 / 9)
        case .square:
            return CanvasDimensions(width: shortEdge, height: shortEdge)
        case .standardPortrait:
            return CanvasDimensions(width: shortEdge, height: shortEdge * 4 / 3)
        case .cinema, .cinemaPortrait, .custom:
            let ratio = resolvedFixedAspectRatio ?? 1
            let long = Double(preset.long)
            return ratio >= 1
                ? CanvasDimensions(width: even(long), height: even(long / ratio))
                : CanvasDimensions(width: even(long * ratio), height: even(long))
        }
    }

    private func sourcePixelDimensions(
        _ sourcePixelSize: CanvasDimensions?
    ) -> CanvasDimensions {
        let source = sourcePixelSize ?? CanvasDimensions(width: 1_920, height: 1_080)
        let crop = crop.clamped()
        let croppedWidth = max(Double(source.width) * crop.width, 2)
        let croppedHeight = max(Double(source.height) * crop.height, 2)

        guard aspectRatio != .adaptive else {
            return CanvasDimensions(
                width: even(croppedWidth),
                height: even(croppedHeight)
            )
        }

        let targetRatio = resolvedFixedAspectRatio ?? croppedWidth / croppedHeight
        if croppedWidth / croppedHeight >= targetRatio {
            return CanvasDimensions(
                width: even(croppedHeight * targetRatio),
                height: even(croppedHeight)
            )
        }
        return CanvasDimensions(
            width: even(croppedWidth),
            height: even(croppedWidth / targetRatio)
        )
    }

    private func even(_ value: Double) -> Int {
        max(Int((value / 2).rounded()) * 2, 2)
    }

    private func even(_ value: Int) -> Int {
        max(value - value % 2, 2)
    }
}
