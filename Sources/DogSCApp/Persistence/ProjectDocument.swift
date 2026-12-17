import Combine
import RecorderCore

/// The single mutable owner of the project currently open in the application.
///
/// ProjectWorkspace owns the document lifetime. EditorStore owns editor commands and
/// transient gestures, but it never keeps a second persisted project snapshot.
@MainActor
final class ProjectDocument: ObservableObject {
    @Published private(set) var project: RecorderProject

    struct Commit {
        let timelineChanged: Bool
        let titleOnly: Bool
    }

    // Both objectWillChange and $project fire before the new value can be
    // read through document.project. Revision-based readers need the opposite
    // ordering so that a synchronous layout cannot cache old data as new.
    private let commits = PassthroughSubject<Commit, Never>()
    var didCommit: AnyPublisher<Commit, Never> { commits.eraseToAnyPublisher() }

    init(project: RecorderProject) {
        self.project = project
    }

    /// Publishes one immutable project snapshot. Returning `false` lets command
    /// callers distinguish a real commit from a no-op without a second diff.
    @discardableResult
    func replace(with replacement: RecorderProject) -> Bool {
        guard replacement != project else { return false }
        let timelineChanged = replacement.timeline != project.timeline
        var titleOnly = false
        if !timelineChanged, replacement.title != project.title {
            var renamed = project
            renamed.title = replacement.title
            titleOnly = replacement == renamed
        }
        let commit = Commit(timelineChanged: timelineChanged, titleOnly: titleOnly)
        project = replacement
        commits.send(commit)
        return true
    }
}
