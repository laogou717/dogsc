import Foundation

public enum OpeningSequencePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case converge = "聚拢"
    case sideSlide = "侧滑"
    case light3D = "轻 3D"
    case rise3D = "升起"
    case orbit3D = "侧旋"
    case focusIn = "入焦"

    case spotlight = "聚光"
    case triptych = "三联"
    case headline = "大字"

    public static let gallery: [Self] = [.spotlight, .triptych, .headline]
    public var isEditorial: Bool { Self.gallery.contains(self) }

    public func progress(_ linear: Double, curve: ElementMotionCurve) -> Double {
        let t = min(1, max(0, linear))
        if (self == .rise3D || self == .orbit3D || self == .focusIn), curve == .smooth { return RecordingLens.ease.value(at: t) }
        return ElementMotionEvaluator.progress(t, curve: curve)
    }

    public var id: String { rawValue }
}

public enum OpeningSequenceElement: String, CaseIterable, Codable, Identifiable, Sendable {
    case screen = "屏幕"
    case camera = "摄像头"
    case stickers = "贴图"

    public var id: String { rawValue }
}

public struct OpeningSequence: Codable, Equatable, Sendable {
    public static let minimumElementDuration: TimeInterval = 0.18

    public var isEnabled: Bool
    public var preset: OpeningSequencePreset
    public var headline: String?
    public var motionCurve: ElementMotionCurve
    public var duration: TimeInterval
    public var stagger: TimeInterval
    public var includedElements: [OpeningSequenceElement]
    public var elementOrder: [OpeningSequenceElement]

    public init(
        isEnabled: Bool = false,
        preset: OpeningSequencePreset = .spotlight,
        headline: String? = nil,
        motionCurve: ElementMotionCurve = .smooth,
        duration: TimeInterval = 1.5,
        stagger: TimeInterval = 0.14,
        includedElements: [OpeningSequenceElement] = OpeningSequenceElement.allCases,
        elementOrder: [OpeningSequenceElement] = [.screen, .camera, .stickers]
    ) {
        self.isEnabled = isEnabled
        self.preset = preset
        self.headline = headline
        self.motionCurve = motionCurve
        self.duration = min(max(duration.isFinite ? duration : 2.2, 0.4), 8)
        self.stagger = min(max(stagger.isFinite ? stagger : 0.16, 0), 1.2)
        self.includedElements = Self.normalized(includedElements, appendingMissing: false)
        self.elementOrder = Self.normalized(elementOrder, appendingMissing: true)
        normalizeTiming()
    }

    public func maximumStagger(for elementCount: Int) -> TimeInterval {
        let gapCount = max(elementCount - 1, 0)
        guard gapCount > 0 else { return 1.2 }
        return min(
            1.2,
            max(duration - Self.minimumElementDuration, 0) / Double(gapCount)
        )
    }

    public func availableElements(hasCamera: Bool, hasOpeningSticker: Bool) -> [OpeningSequenceElement] {
        elementOrder.filter { element in
            switch element {
            case .screen: true
            case .camera: hasCamera
            case .stickers: hasOpeningSticker
            }
        }
    }

    public func participatingElements(hasCamera: Bool, hasOpeningSticker: Bool) -> [OpeningSequenceElement] {
        availableElements(hasCamera: hasCamera, hasOpeningSticker: hasOpeningSticker)
            .filter { includedElements.contains($0) }
    }

    public mutating func normalizeTiming() {
        duration = min(max(duration.isFinite ? duration : 2.2, 0.4), 8)
        let maximum = maximumStagger(for: includedElements.count)
        stagger = min(max(stagger.isFinite ? stagger : 0.16, 0), maximum)
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case preset
        case headline
        case motionCurve
        case duration
        case stagger
        case includedElements
        case elementOrder
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
            preset: try container.decodeIfPresent(OpeningSequencePreset.self, forKey: .preset)
                ?? .light3D,
            headline: try container.decodeIfPresent(String.self, forKey: .headline),
            motionCurve: try container.decodeIfPresent(
                ElementMotionCurve.self,
                forKey: .motionCurve
            ) ?? .swift,
            duration: try container.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 2.2,
            stagger: try container.decodeIfPresent(TimeInterval.self, forKey: .stagger) ?? 0.16,
            includedElements: try container.decodeIfPresent(
                [OpeningSequenceElement].self,
                forKey: .includedElements
            ) ?? OpeningSequenceElement.allCases,
            elementOrder: try container.decodeIfPresent(
                [OpeningSequenceElement].self,
                forKey: .elementOrder
            ) ?? [.screen, .camera, .stickers]
        )
    }

    private static func normalized(
        _ elements: [OpeningSequenceElement],
        appendingMissing: Bool
    ) -> [OpeningSequenceElement] {
        var seen = Set<OpeningSequenceElement>()
        var result = elements.filter { seen.insert($0).inserted }
        if appendingMissing {
            result.append(contentsOf: OpeningSequenceElement.allCases.filter { !seen.contains($0) })
        }
        return result
    }
}
