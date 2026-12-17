import Foundation

/// Organization lives in the catalog. A file and all its timeline references
/// keep their original path, even when it belongs to a different favorites group.
public struct MediaFolderIndex: Codable, Equatable, Sendable {
    public struct Folder: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var name: String
        public let generatedKind: MediaAssetKind?
    }

    public private(set) var folders: [Folder] = []
    private var membership: [UUID: UUID] = [:]

    public init() {}

    public func folder(_ id: UUID?) -> Folder? {
        guard let id else { return nil }
        return folders.first { $0.id == id }
    }

    public func location(of item: UUID) -> UUID? { membership[item] }

    public var counts: [UUID: Int] {
        membership.values.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    /// A renamed generation folder keeps receiving that kind. Never claim a
    /// user's folder with the same title, or reshuffle previously filed media.
    @discardableResult
    public mutating func create(_ name: String, items: Set<UUID> = [], generatedKind: MediaAssetKind? = nil,
                                atStart: Bool = false) -> UUID? {
        if let generatedKind, let old = folders.first(where: { $0.generatedKind == generatedKind }) {
            move(items, to: old.id)
            return old.id
        }
        guard let title = uniqueName(name) else { return nil }
        let id = UUID()
        folders.insert(Folder(id: id, name: title, generatedKind: generatedKind), at: atStart ? 0 : folders.endIndex)
        move(items, to: id)
        return id
    }

    public mutating func rename(_ id: UUID, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }),
              let title = uniqueName(name, except: id) else { return }
        folders[index].name = title
    }

    private func uniqueName(_ name: String, except id: UUID? = nil) -> String? {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        var title = base
        var suffix = 2
        while folders.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
            title = "\(base) \(suffix)"
            suffix += 1
        }
        return title
    }

    public mutating func move(_ ids: Set<UUID>, to destination: UUID?) {
        guard destination == nil || folder(destination) != nil else { return }
        for id in ids { membership[id] = destination }
    }

    public mutating func dissolve(_ id: UUID) {
        folders.removeAll { $0.id == id }
        membership = membership.filter { $0.value != id }
    }

    public mutating func retain(_ liveIDs: Set<UUID>) {
        guard !membership.isEmpty else { return }
        let valid = Set(folders.map(\.id))
        membership = membership.filter { liveIDs.contains($0.key) && valid.contains($0.value) }
    }
}
