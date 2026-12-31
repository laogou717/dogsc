import Foundation

enum ProjectPackageDisposal {
    nonisolated static func moveToTrash(
        _ url: URL,
        cache: PreparedVideoVault? = .application,
        move: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) async throws {
        try await perform(priority: .userInitiated) {
            let owner = PreparedVideoOwner(url)
            try move(url)
            if let owner { try? cache?.remove(owner) }
        }
    }

    nonisolated static func perform(
        priority: TaskPriority,
        operation: @escaping @Sendable () throws -> Void
    ) async throws {
        let worker = Task.detached(priority: priority) {
            try Task.checkCancellation()
            try operation()
            try Task.checkCancellation()
        }
        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
