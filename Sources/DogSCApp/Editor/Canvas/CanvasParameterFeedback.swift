import Foundation
import Observation

@MainActor @Observable
final class CanvasParameterFeedback {
    struct Value: Equatable {
        let owner: UUID
        let title: String
        let text: String
    }
    private(set) var value: Value?
    func display(owner: UUID, title: String, text: String?) {
        if let text { value = Value(owner: owner, title: title, text: text) }
        else if value?.owner == owner { value = nil }
    }
}
