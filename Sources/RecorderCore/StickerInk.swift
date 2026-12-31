import Foundation

/// Geometry is expressed in the unrotated output plane. Width is the clip's
/// span (tip to tail for an arrow). A box's height is independent, in the
/// same canvas-width units. Pen, radius and head sizes are 1920-wide points.
public struct StickerInk: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case arrow = "ink.arrow"
        case loopArrow = "ink.loopArrow"
        case pointer = "ink.pointer"
        case focus = "ink.focus"
        case encircle = "ink.encircle"
        case underline = "ink.underline"
        case marker = "ink.marker"
        case steps = "ink.steps"
        case bubble = "ink.bubble"

        public var isArrow: Bool { self == .arrow || self == .loopArrow }
        public var hasBox: Bool { self == .focus || self == .encircle || self == .marker }
        public var hasEndpoints: Bool { isArrow || self == .underline }
        public var hasText: Bool { self == .steps || self == .bubble }
        public var defaultDuration: Double {
            switch self {
            case .arrow: 0.85
            case .loopArrow: 1.2
            case .pointer: 1.25
            case .focus: 0.88
            case .encircle: 1.09
            case .underline: 1
            case .marker: 0.93
            case .steps: 1.3
            case .bubble: 0.91
            }
        }

        public var defaultWidth: Double {
            switch self {
            case .arrow: 0.175
            case .loopArrow: 0.213
            case .pointer: 0.056
            case .focus: 0.193
            case .encircle: 0.145
            case .underline: 0.21
            case .marker: 0.157
            case .steps: 0.224
            case .bubble: 0.154
            }
        }
    }

    public enum Style: String, CaseIterable, Codable, Sendable {
        case minimal, sketch, gloss
    }

    public var style: Style
    public var height: Double
    public var stroke: Double
    public var radius: Double
    public var bend: Double
    public var head: Double
    /// Cursor hot spot relative to its body centre, in body widths.
    public static let pointerTip = CompositionPoint(x: -0.40, y: -0.46)
    /// Local vector from click point to approach origin, in canvas widths.
    /// Neither endpoint should wander when the user resizes the cursor.
    public var approachX: Double
    public var approachY: Double
    /// Local source seconds. A zero duration means an immediate appearance.
    public var duration: Double
    public var delay: Double

    public init(_ kind: Kind, style: Style) {
        self.style = style
        height = switch kind {
        case .encircle: style == .minimal ? kind.defaultWidth : 0.094
        case .marker: 0.041
        default: 0.086
        }
        stroke = switch style {
        case .minimal: 7
        case .sketch: kind == .focus ? 11 : 15
        case .gloss: kind == .arrow ? 26 : 20
        }
        radius = switch style {
        case .minimal: 18
        case .sketch: 3
        case .gloss: 22
        }
        bend = kind == .loopArrow ? -0.26 : (kind == .arrow && style != .minimal ? -0.18 : 0)
        head = switch style {
        case .minimal: 30
        case .sketch: 49
        case .gloss: 62
        }
        approachX = Kind.pointer.defaultWidth * 1.15
        approachY = Kind.pointer.defaultWidth * 1.15
        duration = kind.defaultDuration
        delay = 0
    }

    public var isValid: Bool {
        (0.005...2).contains(height) && (1...64).contains(stroke)
            && (0...300).contains(radius) && (-1...1).contains(bend)
            && (4...180).contains(head) && (-5...5).contains(approachX)
            && (-5...5).contains(approachY) && (0...5).contains(duration) && (0...5).contains(delay)
    }

    /// Sampling is stateless. A split or a seek needs no animation player,
    /// and every held frame has exactly the same visual signature.
    public func progress(at localTime: TimeInterval) -> Double {
        guard localTime >= delay else { return 0 }
        guard duration > 0 else { return 1 }
        return min(1, (localTime - delay) / duration)
    }
}

extension StickerDesign {
    public var inkKind: StickerInk.Kind? {
        motion == nil ? nil : StickerInk.Kind(rawValue: symbol)
    }
}
