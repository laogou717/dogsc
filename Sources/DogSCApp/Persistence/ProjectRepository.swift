import Foundation
import RecorderCore

/// A process-local identity for one open project session. The package URL is
/// deliberately not the identity because saving a project can move that
/// package while delayed autosaves are still waiting to run.
final class ProjectSessionEpoch: NSObject, Sendable {}

struct ProjectSaveReceipt: Equatable, Sendable {
    let committedRevision: Int
}

struct ProjectMoveReceipt: Sendable {
    let session: RecordingSession
    let save: ProjectSaveReceipt
}

struct ProjectLoadResult: Sendable {
    let project: RecorderProject
    let session: RecordingSession
    /// True only when `project.json` could not be read/decoded/validated and
    /// the last known-good rolling snapshot was used instead.
    let recoveredFromPreviousRevision: Bool
    /// Main-track segments dropped because their recording is gone from the
    /// project. Loading repairs them so the editor can still open.
    var droppedSourceSegments: Int = 0
    var upgradedSchema = false
}

enum ProjectRepositoryError: LocalizedError, Equatable, Sendable {
    case sessionMismatch
    case inactiveEpoch
    case projectWriteTimedOut

    var errorDescription: String? {
        switch self {
        case .sessionMismatch:
            return appLocalized("项目保存会话与当前项目不一致。")
        case .inactiveEpoch:
            return appLocalized("项目保存会话已经关闭。")
        case .projectWriteTimedOut:
            return appLocalized("项目文件写入超时，已终止本次保存；素材文件不会受影响。")
        }
    }
}

/// The staging write is deliberately outside ProjectRepository. This gate
/// gives the tiny project.json write a finite terminal state without waiting
/// for a misbehaving filesystem operation to observe Swift task cancellation.
private final class ProjectStageContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?
    private var isResolved = false

    init(continuation: CheckedContinuation<URL, any Error>) {
        self.continuation = continuation
    }

    func resolve(_ result: Result<URL, any Error>) {
        lock.lock()
        guard !isResolved else {
            lock.unlock()
            if case let .success(stagedURL) = result {
                ProjectStore.discardStagedProject(at: stagedURL)
            }
            return
        }
        isResolved = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// The only ordered writer used by AppModel for project.json.
///
/// Every mutation carries both a monotonically increasing revision and a
/// session epoch. The actor is also the move/delete barrier: once a final flush
/// or invalidation returns, an older autosave can no longer publish bytes for
/// that epoch.
actor ProjectRepository {
    private struct EpochState: Sendable {
        var packagePath: String
        var knownPackagePaths: Set<String>
        var highestCommittedRevision: Int = -1
        var highestMovedRevision: Int = -1
    }

    private var epochs: [ProjectSessionEpoch: EpochState] = [:]
    // Keep a closed token recognizable as long as any delayed writer holds it.
    private let invalidatedEpochs = NSHashTable<ProjectSessionEpoch>.weakObjects()

    func save(
        project: RecorderProject,
        session: RecordingSession,
        epoch: ProjectSessionEpoch,
        revision: Int
    ) async throws -> ProjectSaveReceipt? {
        try await persist(
            project: project,
            session: session,
            epoch: epoch,
            revision: revision
        )
    }

    /// An explicit actor barrier used before closing or moving a project.
    func flush(
        project: RecorderProject,
        session: RecordingSession,
        epoch: ProjectSessionEpoch,
        revision: Int
    ) async throws -> ProjectSaveReceipt? {
        try await persist(
            project: project,
            session: session,
            epoch: epoch,
            revision: revision
        )
    }

    /// Flushes the final snapshot and moves the package in one actor turn, so
    /// no autosave can target the old package path between those operations.
    func flushAndMove(
        project: RecorderProject,
        session: RecordingSession,
        epoch: ProjectSessionEpoch,
        revision: Int,
        destinationURL: URL,
        replacingExisting: Bool = false
    ) async throws -> ProjectMoveReceipt {
        guard let receipt = try await persist(
            project: project,
            session: session,
            epoch: epoch,
            revision: revision
        ) else {
            throw ProjectRepositoryError.inactiveEpoch
        }

        guard var state = epochs[epoch] else {
            throw ProjectRepositoryError.inactiveEpoch
        }
        let activeSession = RecordingSession(
            packageURL: URL(fileURLWithPath: state.packagePath, isDirectory: true)
        )
        // Staging yields the actor. A newer rename may have finished in the
        // meantime. A newer ordinary edit, however, still needs this move.
        guard revision > state.highestMovedRevision else {
            return ProjectMoveReceipt(session: activeSession, save: receipt)
        }
        let moved = try ProjectStore.moveSession(activeSession, to: destinationURL, replacingExisting: replacingExisting)
        state.highestMovedRevision = revision
        state.packagePath = Self.canonicalPath(for: moved)
        state.knownPackagePaths.insert(Self.canonicalPath(for: moved))
        epochs[epoch] = state
        return ProjectMoveReceipt(session: moved, save: receipt)
    }

    func invalidate(epoch: ProjectSessionEpoch) {
        invalidatedEpochs.add(epoch)
        epochs.removeValue(forKey: epoch)
    }

    private func persist(
        project: RecorderProject,
        session: RecordingSession,
        epoch: ProjectSessionEpoch,
        revision: Int
    ) async throws -> ProjectSaveReceipt? {
        guard !invalidatedEpochs.contains(epoch) else { return nil }
        let requestedPath = Self.canonicalPath(for: session)
        let state = epochs[epoch] ?? EpochState(packagePath: requestedPath, knownPackagePaths: [requestedPath])
        guard state.knownPackagePaths.contains(requestedPath) else {
            throw ProjectRepositoryError.sessionMismatch
        }

        guard revision > state.highestCommittedRevision else {
            epochs[epoch] = state
            return ProjectSaveReceipt(
                committedRevision: state.highestCommittedRevision
            )
        }

        let activePackagePath = state.packagePath
        let activeSession = RecordingSession(
            packageURL: URL(fileURLWithPath: activePackagePath, isDirectory: true)
        )

        // SAV-001: validation/encoding and the temporary-file write must not
        // occupy the repository actor. A filesystem or encoder stall in one
        // debounced autosave previously blocked the final flush behind it,
        // leaving both the toolbar and “正在安全写入” phase running forever.
        // Each revision writes a private staging file while the actor remains
        // re-entrant; only the newest still-valid revision may atomically
        // publish that file as project.json.
        epochs[epoch] = state
        let stagedURL: URL
        do {
            stagedURL = try await Self.stageProjectWithTimeout(
                project,
                session: activeSession
            )
        } catch {
            guard let current = epochs[epoch] else { return nil }
            if revision <= current.highestCommittedRevision {
                return ProjectSaveReceipt(committedRevision: current.highestCommittedRevision)
            }
            if current.packagePath != activePackagePath {
                // The move may have removed the staging directory mid-write.
                return try await persist(project: project, session: session, epoch: epoch, revision: revision)
            }
            throw error
        }

        guard !invalidatedEpochs.contains(epoch),
              var currentState = epochs[epoch] else {
            ProjectStore.discardStagedProject(at: stagedURL)
            return nil
        }
        // A package move carries an already-written private staging file with
        // it. Publish or discard it at the current location, even if the old
        // path now belongs to another open project.
        let currentSession = RecordingSession(packageURL: URL(fileURLWithPath: currentState.packagePath, isDirectory: true))
        let stagedRevision = currentSession.packageURL.appendingPathComponent(stagedURL.lastPathComponent)
        defer { ProjectStore.discardStagedProject(at: stagedRevision) }
        guard revision > currentState.highestCommittedRevision else {
            return ProjectSaveReceipt(committedRevision: currentState.highestCommittedRevision)
        }
        if currentState.packagePath != activePackagePath && !FileManager.default.fileExists(atPath: stagedRevision.path) {
            ProjectStore.discardStagedProject(at: stagedURL)
            return try await persist(project: project, session: session, epoch: epoch, revision: revision)
        }
        try ProjectStore.commitStagedProject(
            at: stagedRevision,
            session: currentSession,
            assumeExistingIsValid: currentState.highestCommittedRevision >= 0
        )
        currentState.highestCommittedRevision = revision
        epochs[epoch] = currentState
        return ProjectSaveReceipt(committedRevision: revision)
    }

    private nonisolated static func stageProjectWithTimeout(
        _ project: RecorderProject,
        session: RecordingSession
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ProjectStageContinuationGate(continuation: continuation)
            let timeout = Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                gate.resolve(.failure(ProjectRepositoryError.projectWriteTimedOut))
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result {
                    try ProjectStore.stageProject(project, session: session)
                }
                timeout.cancel()
                gate.resolve(result)
            }
        }
    }

    private static func canonicalPath(for session: RecordingSession) -> String {
        session.packageURL.standardizedFileURL.path
    }
}

