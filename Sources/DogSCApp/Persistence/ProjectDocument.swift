import Combine
import RecorderCore

@MainActor
final class ProjectDocument: ObservableObject {
    @Published private(set) var project: RecorderProject

    struct Commit {
        let timelineChanged: Bool
        let titleOnly: Bool
    }

    private let commits = PassthroughSubject<Commit, Never>()
    var didCommit: AnyPublisher<Commit, Never> { commits.eraseToAnyPublisher() }

    init(project: RecorderProject) {
        self.project = project
    }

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
