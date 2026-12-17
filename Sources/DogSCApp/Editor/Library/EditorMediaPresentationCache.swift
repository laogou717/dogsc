import RecorderCore

/// Search and ordering depend on the catalog, not hover, selection or scroll.
@MainActor
final class EditorMediaPresentationCache {
    private enum Catalog: Equatable {
        case project([MediaAsset])
        case library([AssetLibrary.Entry])
    }
    private var catalog: Catalog?
    private var ordered: [MediaAsset] = []
    private var lastFilter: String?
    private var lastQuery = ""
    private var result: [MediaAsset] = []

    func assets(project: [MediaAsset], library: [AssetLibrary.Entry], scope: String,
                filter: String, query: String) -> [MediaAsset] {
        let source: Catalog = scope == "project" ? .project(project) : .library(library)
        if source != catalog {
            let items: [MediaAsset]
            switch source {
            case let .project(assets):
                items = assets
            case let .library(entries):
                items = entries.filter(\.favorite).map {
                    MediaAsset(id: $0.id, path: $0.path, kind: $0.kind, name: $0.name, importedAt: $0.addedAt)
                }
            }
            ordered = items.sorted {
                $0.importedAt == $1.importedAt ? $0.id.uuidString < $1.id.uuidString : $0.importedAt > $1.importedAt
            }
            catalog = source
            lastFilter = nil
        }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard filter != lastFilter || text != lastQuery else { return result }
        let kind = MediaAssetKind(rawValue: filter)
        if filter == "recording" {
            result = []
        } else if kind == nil && text.isEmpty {
            result = ordered
        } else {
            result = ordered.filter {
                (kind == nil || $0.kind == kind) && (text.isEmpty || $0.name.localizedCaseInsensitiveContains(text))
            }
        }
        lastFilter = filter
        lastQuery = text
        return result
    }
}
