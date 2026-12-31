import Foundation

enum MotionElementTarget: Equatable, Hashable, Sendable {
    case overlay(UUID)
    case mainTrack(UUID)

    var selection: EditorSelection {
        switch self {
        case let .overlay(id): .animation(id)
        case let .mainTrack(id): .primarySegment(id)
        }
    }
}
