import Foundation

/// A clip-local correction applied after the source crop and before canvas
/// placement. Quarter turns keep the whole frame. Straightening fills the
/// resulting rectangle, without changing its aspect as the slider moves.
public struct MediaRotation: Codable, Equatable, Hashable, Sendable {
    public static let adjustmentRange: ClosedRange<Double> = -45...45
    public let quarterTurns: Int
    public let adjustment: Double

    public init(quarterTurns: Int = 0, adjustment: Double = 0) {
        self.quarterTurns = (quarterTurns % 4 + 4) % 4
        let degrees = adjustment.isFinite ? min(max(adjustment, Self.adjustmentRange.lowerBound),
                                                Self.adjustmentRange.upperBound) : 0
        self.adjustment = (degrees * 10).rounded() / 10
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(quarterTurns: try c.decode(Int.self, forKey: .quarterTurns),
                  adjustment: try c.decode(Double.self, forKey: .adjustment))
    }

    public var nonIdentity: Self? { quarterTurns == 0 && adjustment == 0 ? nil : self }
    public var swapsAxes: Bool { !quarterTurns.isMultiple(of: 2) }

    /// Input and output use top-left coordinates. The same coefficients drive
    /// source-attached overlays, pointer hit testing and the Core Image render.
    public struct Transform: Equatable, Sendable {
        public let sourceAspect: Double
        public let swapsAxes: Bool
        public let cosine: Double
        public let sine: Double

        public init(rotation: MediaRotation, sourceAspect: Double) {
            let aspect = sourceAspect.isFinite && sourceAspect > 0 ? sourceAspect : 1
            self.sourceAspect = aspect
            swapsAxes = rotation.swapsAxes
            let angle = rotation.adjustment * .pi / 180
            let c = cos(angle), s = sin(angle)
            // Maximum of the two inverse-rotated box extents. Quarter turns
            // are exact axis permutations, even for very large source frames.
            let scale = c + abs(s) * max(aspect, 1 / aspect)
            switch rotation.quarterTurns {
            case 1: (cosine, sine) = (-s * scale, c * scale)
            case 2: (cosine, sine) = (-c * scale, -s * scale)
            case 3: (cosine, sine) = (s * scale, -c * scale)
            default: (cosine, sine) = (c * scale, s * scale)
            }
        }

        public var outputAspect: Double { swapsAxes ? 1 / sourceAspect : sourceAspect }

        public func forward(_ point: NormalizedPoint) -> NormalizedPoint {
            let x = (point.x - 0.5) * sourceAspect, y = point.y - 0.5
            return .init(x: 0.5 + (cosine * x - sine * y) / (swapsAxes ? 1 : sourceAspect),
                         y: 0.5 + (sine * x + cosine * y) / (swapsAxes ? sourceAspect : 1))
        }

        public func inverse(_ point: NormalizedPoint) -> NormalizedPoint {
            let x = (point.x - 0.5) * (swapsAxes ? 1 : sourceAspect)
            let y = (point.y - 0.5) * (swapsAxes ? sourceAspect : 1)
            let determinant = cosine * cosine + sine * sine
            return .init(x: 0.5 + (cosine * x + sine * y) / (sourceAspect * determinant),
                         y: 0.5 + (-sine * x + cosine * y) / determinant)
        }
    }
}
