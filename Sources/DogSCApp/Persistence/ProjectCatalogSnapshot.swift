import Foundation

struct ProjectCatalogSnapshot: Equatable, Sendable {
    let recent: [URL]
    let recoverable: [URL]

    nonisolated static func load() -> ProjectCatalogSnapshot {
        let recentCandidates = ProjectStore.recentProjectURLs(limit: 50)
        return ProjectCatalogSnapshot(
            recent: Array(recentCandidates.prefix(8)),
            recoverable: ProjectStore.recoverableProjectURLs(
                recentCandidates: recentCandidates
            )
        )
    }
}
