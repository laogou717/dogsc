import Foundation
import RecorderCore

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
    let recoveredFromPreviousRevision: Bool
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

actor ProjectRepository {
    private struct EpochState: Sendable {
        var packagePath: String
        var knownPackagePaths: Set<String>
        var highestCommittedRevision: Int = -1
        var highestMovedRevision: Int = -1
    }

    private var epochs: [ProjectSessionEpoch: EpochState] = [:]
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
                return try await persist(project: project, session: session, epoch: epoch, revision: revision)
            }
            throw error
        }

        guard !invalidatedEpochs.contains(epoch),
              var currentState = epochs[epoch] else {
            ProjectStore.discardStagedProject(at: stagedURL)
            return nil
        }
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

