import Foundation

public enum ElementMotionCurve: String, CaseIterable, Codable, Identifiable, Sendable {
    case smooth
    case swift
    case gentle

    public var id: String { rawValue }
}

enum ElementMotionEvaluator {
    static func progress(_ linearProgress: Double, curve: ElementMotionCurve) -> Double {
        let x = min(max(linearProgress.isFinite ? linearProgress : 0, 0), 1)
        switch curve {
        case .smooth:
            return x * x * x * (x * (x * 6 - 15) + 10)
        case .swift:
            return 1 - pow(1 - x, 4)
        case .gentle:
            return 1 - pow(1 - x, 3)
        }
    }
}
