import Combine
import Foundation
import RecorderCore


/// Owns the one project document and its complete persistence epoch lifecycle.
/// UI policy, app phase transitions, media presentation, and recording control
/// deliberately remain in AppModel.
@MainActor
final class ProjectWorkspace: ObservableObject {
    let document: ProjectDocument
    var onFailure: ((String) -> Void)?

    var session: RecordingSession? { persistence.session }
    var isSaved: Bool { persistence.isSaved }
    var status: ProjectPersistenceStatus { persistence.status }

    private let persistence: ProjectSessionPersistenceController
    private var subscriptions = Set<AnyCancellable>()
    private enum Origin { case inMemory, loading, opened }
    private var origin = Origin.inMemory

    init(
        document: ProjectDocument,
        persistence: ProjectSessionPersistenceController
    ) {
        self.document = document
        self.persistence = persistence

        document.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        document.$project
            .dropFirst()
            .sink { [weak self] project in
                guard let self, self.origin != .loading else { return }
                self.persistence.scheduleAutosave(project)
            }
            .store(in: &subscriptions)
        persistence.onStateChange = { [weak self] in
            self?.objectWillChange.send()
        }
        persistence.onFailure = { [weak self] message in
            self?.onFailure?(message)
        }
    }

    convenience init() {
        self.init(
            document: ProjectDocument(project: RecorderProject()),
            persistence: ProjectSessionPersistenceController()
        )
    }



    /// Publishing the disk snapshot must not arm autosave. A viewer left
    /// open while another instance edits the same package is not a writer.
    func open(_ snapshot: ProjectOpenSnapshot) {
        origin = .loading
        persistence.activate(session: snapshot.session, isSaved: snapshot.isSaved)
        document.replace(with: snapshot.project)
        origin = .opened
        if snapshot.needsInitialSave { persistence.scheduleAutosave(document.project) }
    }

    func activate(session: RecordingSession, isSaved: Bool, restoringUnsavedChanges: Bool = false) {
        origin = .inMemory
        persistence.activate(session: session, isSaved: isSaved)
        if restoringUnsavedChanges { persistence.scheduleAutosave(document.project) }
    }

    /// A move can persist a proposed title before it is safe to publish it.
    /// Adopting that title must not schedule an identical second save.
    func applyPersistedTitle(_ title: String) {
        var updated = document.project
        updated.title = title
        let previous = origin
        origin = .loading
        defer { origin = previous }
        document.replace(with: updated)
    }

    @discardableResult
    func flush(_ project: RecorderProject) async throws -> ProjectSaveReceipt? {
        try await persistence.flush(project)
    }

    @discardableResult
    func move(
        _ project: RecorderProject,
        to destination: URL
    ) async throws -> ProjectMoveReceipt? {
        try await persistence.move(project, to: destination)
    }

    @discardableResult
    func moveAndInvalidate(
        _ project: RecorderProject,
        to destination: URL,
        replacingExisting: Bool = false
    ) async throws -> ProjectMoveReceipt? {
        try await persistence.moveAndInvalidate(project, to: destination, replacingExisting: replacingExisting)
    }

    @discardableResult
    func flushAndInvalidate(_ project: RecorderProject) async throws -> RecordingSession? {
        if origin == .opened, isSaved, status == .clean, project == document.project {
            return await persistence.invalidateCurrentSession()
        }
        return try await persistence.flushAndInvalidate(project)
    }

    @discardableResult
    func invalidateCurrentSession() async -> RecordingSession? {
        await persistence.invalidateCurrentSession()
    }
}
