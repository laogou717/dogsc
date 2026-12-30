import Foundation
import RecorderCore
import SwiftUI

struct ProjectFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var tint = 1
    var sticker = "camera"
    var badge = "film"
    var whiteEdge = true
    var photograph: UUID?
    var fillsCover = false
}

/// Folders are local collections. Grouping projects never relocates a package
/// (which might be open in the editor or live on a removable drive).
@MainActor
final class ProjectLibraryIndex: ObservableObject {
    static let shared = ProjectLibraryIndex()
    struct Details: Codable, Equatable {
        var folder: UUID?
        var favorite = false
        var created: Date?
        var time: Double = 0
    }
    private struct Catalog: Codable {
        var folders: [ProjectFolder] = []
        var links: [String: Details] = [:]
    }
    private let defaults: UserDefaults
    private static let key = "DogSC.projectLibrary.v1"
    // Membership, favorites and playhead changes update tiles in place.
    // File moves and recency changes must also replace the scan results.
    @Published private(set) var listingRevision: UInt64 = 0
    func refreshListing() { listingRevision &+= 1 }

    @Published private var catalog: Catalog {
        didSet {
            if let bytes = try? PropertyListEncoder().encode(catalog) {
                defaults.set(bytes, forKey: Self.key)
            }
        }
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        catalog = defaults.data(forKey: Self.key).flatMap { try? PropertyListDecoder().decode(Catalog.self, from: $0) } ?? Catalog()
    }

    var folders: [ProjectFolder] { catalog.folders }
    var knownPaths: [String] { Array(catalog.links.keys) }
    func details(_ url: URL) -> Details { catalog.links[url.standardizedFileURL.path] ?? Details() }

    func save(_ folder: ProjectFolder) {
        if let i = catalog.folders.firstIndex(where: { $0.id == folder.id }) {
            let old = catalog.folders[i].photograph
            catalog.folders[i] = folder
            if let old, old != folder.photograph { FolderArtwork.discard(old) }
        } else { catalog.folders.append(folder) }
    }
    func remove(_ folder: ProjectFolder) {
        var next = catalog
        next.folders.removeAll { $0.id == folder.id }
        for path in next.links.keys where next.links[path]?.folder == folder.id {
            next.links[path]?.folder = nil
        }
        catalog = next
        if let id = folder.photograph { FolderArtwork.discard(id) }
    }

    /// Validate the group against one live catalog, then publish one change.
    /// A stale drag must never silently move a subset or recreate a removed link.
    func moveProjects(ids: Set<String>, in projects: [LibraryProject], to folder: UUID?) {
        guard !ids.isEmpty, folder == nil || folders.contains(where: { $0.id == folder }) else { return }
        let items = projects.filter { ids.contains($0.id) }
        guard items.count == ids.count else { return }
        var next = catalog
        var changed = false
        for item in items where details(item.url).folder != folder {
            next.links[item.url.standardizedFileURL.path, default: Details()].folder = folder
            changed = true
        }
        if changed { catalog = next }
    }

    func assign(_ url: URL, to folder: UUID?) {
        guard folder == nil || folders.contains(where: { $0.id == folder }) else { return }
        catalog.links[url.standardizedFileURL.path, default: Details()].folder = folder
    }

    func toggleFavorite(_ url: URL) {
        catalog.links[url.standardizedFileURL.path, default: Details()].favorite.toggle()
    }

    func contains(_ url: URL) -> Bool { catalog.links[url.standardizedFileURL.path] != nil }
    func register(_ url: URL) {
        let path = url.standardizedFileURL.path
        if catalog.links[path] == nil { catalog.links[path] = Details() }
        refreshListing()
    }
    func forget(_ url: URL) {
        catalog.links.removeValue(forKey: url.standardizedFileURL.path)
        refreshListing()
    }
    func moved(from old: URL, to new: URL) {
        let oldPath = old.standardizedFileURL.path
        let newPath = new.standardizedFileURL.path
        guard oldPath != newPath, let details = catalog.links[oldPath] else {
            register(new)
            return
        }
        var next = catalog
        next.links.removeValue(forKey: oldPath)
        next.links[newPath] = details
        catalog = next
        refreshListing()
    }
    func remember(_ time: Double, url: URL, created: Date) {
        guard time.isFinite, time >= 0 else { return }
        var entry = details(url)
        entry.time = time
        entry.created = created
        catalog.links[url.standardizedFileURL.path] = entry
    }
    func position(_ url: URL, created: Date) -> Double {
        let entry = details(url)
        guard let date = entry.created,
              floor(date.timeIntervalSince1970) == floor(created.timeIntervalSince1970) else { return 0 }
        return entry.time
    }
}

struct LibraryProject: Identifiable, Sendable {
    let url: URL
    let title: String
    let modified: Date
    var id: String { url.path }

    static func scan(known: [String]) -> [LibraryProject] {
        var seen = Set<String>()
        let urls = ProjectStore.recentProjectURLs(limit: Int.max) + known.map { URL(fileURLWithPath: $0, isDirectory: true) }
        return urls.compactMap { url in
            guard !Task.isCancelled, seen.insert(url.standardizedFileURL.path).inserted,
                  let date = try? url.appendingPathComponent("project.json")
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return Self(url: url, title: ProjectStore.projectSummary(at: url).displayTitle, modified: date)
        }
    }
}
