import Foundation

enum EditorExternalAction: Equatable, Sendable {
    case export
    case importRecording
    case windowDeactivation
    case windowClosing

    var interactionPolicy: EditorInteractionEndPolicy {
        .cancel
    }
}

enum EditorInteractionEndPolicy: Equatable, Sendable {
    case cancel
}

enum EditorExternalActionPreparation: Equatable, Sendable {
    case ready
    case committedDraft
    case cancelledDraft
}
