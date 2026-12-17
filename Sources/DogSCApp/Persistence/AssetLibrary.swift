import AppKit
import Darwin
import Foundation
import RecorderCore

/// Favorites, reusable files and project-owned media have separate catalogs.
@MainActor
final class AssetLibrary: ObservableObject {
    static let shared = AssetLibrary()
    static let sharedMediaFolder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DogSC/共享素材", isDirectory: true)
    static let sharedMedia = AssetLibrary(folder: sharedMediaFolder, purpose: .sharedMedia)
    static let folderKey = "cn.laogou.dogsc.asset-library-folder"

    struct RemoteSource: Codable, Equatable, Sendable {
        var url: String
        var pageURL: String
        var licenseURL: String?
        var sha256: String
    }

    struct Entry: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        /// Absolute path (library files and user files alike).
        var path: String
        var kind: MediaAssetKind
        var name: String
        var favorite: Bool
        /// Created or downloaded by the AI into the library folder.
        var generated: Bool
        /// Where this favourite was taken from, when favouriting copied the
        /// file in. Lets the original tile still read as favourited.
        var origin: String?
        /// The file or folder the library owns because favouriting copied it
        /// in, and may therefore take away again. Optional so an index
        /// written before this existed still decodes.
        var copiedRoot: String?
        /// Immutable source versions of one logical motion, oldest first.
        /// Every version belongs to this single library entry.
        var revisionPaths: [String]?
        var remoteSource: RemoteSource?
        var addedAt = Date()

        func references(_ path: String) -> Bool {
            let wanted = AssetLibrary.fileKey(path)
            return ([self.path] + (revisionPaths ?? [])).contains { AssetLibrary.fileKey($0) == wanted }
        }

        var exists: Bool { FileManager.default.fileExists(atPath: path) }
        /// Files owned by this entry, including its immutable source versions.
        var ownedFiles: [URL] {
            let versions = revisionPaths ?? []
            var files = copiedRoot.map { [URL(fileURLWithPath: $0)] } ?? []
            if files.isEmpty, generated { files.append(URL(fileURLWithPath: versions.first ?? path)) }
            files += versions.dropFirst().map { URL(fileURLWithPath: $0) }
            return files.filter { file in
                !files.contains { $0 != file && file.path.hasPrefix($0.path + "/") }
            }
        }
    }

    /// Everything one removal has to put back, including files it trashed.
    struct Removal: Equatable {
        var entries: [Entry]
        /// Where each trashed item now sits, by the path it came from.
        var trashed: [String: URL]
    }

    enum LibraryError: LocalizedError {
        case copyFailed(name: String, reason: String)
        var errorDescription: String? {
            switch self {
            case let .copyFailed(name, reason):
                String(format: appLocalized("无法把「%@」复制进素材库：%@"), name, reason)
            }
        }
    }

    @Published private(set) var entries: [Entry] = [] {
        didSet {
            favoriteKeys = nil
            cachedFavoriteFolders = nil
            favoriteQueries.removeAll(keepingCapacity: true)
            entryIndexByFileKey = nil
        }
    }
    private var favoriteKeys: Set<String>?
    private var favoriteQueries: [String: Bool] = [:]
    private var entryIndexByFileKey: [String: Int]?
    @Published private(set) var lastRemoval: Removal?

    private let folderOverride: URL?
    private enum Purpose: Sendable { case favorites, project, sharedMedia }
    private let purpose: Purpose
    private var reloadGeneration: UInt64 = 0
    private var backgroundReloadTask: Task<Void, Never>?
    private static var currentProject: AssetLibrary?

    convenience init(folder: URL? = nil, isProject: Bool = false) {
        self.init(folder: folder, purpose: isProject ? .project : .favorites)
    }

    private init(folder: URL?, purpose: Purpose) {
        folderOverride = folder
        self.purpose = purpose
        reload()
    }

    static func projectAssets(in package: URL) -> AssetLibrary {
        let folder = package.standardizedFileURL.appendingPathComponent("AI/素材", isDirectory: true)
        if let currentProject, currentProject.folder == folder { return currentProject }
        let catalog = AssetLibrary(folder: folder, isProject: true)
        currentProject = catalog
        return catalog
    }

    var folder: URL {
        if let folderOverride { return folderOverride }
        if let path = UserDefaults.standard.string(forKey: Self.folderKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return movies.appendingPathComponent("DogSC", isDirectory: true)
            .appendingPathComponent("素材库", isDirectory: true)
    }

    func setFolder(_ url: URL) {
        UserDefaults.standard.set(url.standardizedFileURL.path, forKey: Self.folderKey)
        reload()
    }

    nonisolated static func subfolderName(for kind: MediaAssetKind) -> String {
        switch kind {
        case .animation: "动效"
        case .image: "图片"
        case .audio: "音频"
        case .video: "视频"
        }
    }

    /// Where the AI saves a new file of this kind.
    func folder(for kind: MediaAssetKind) -> URL {
        let url = folder.appendingPathComponent(Self.subfolderName(for: kind), isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // Favorites keep their grouping beside the existing array index, so
    // legacy readers and the independent catalog scan keep the same format.
    @Published private(set) var mediaFolders = MediaFolderIndex() {
        didSet { cachedFavoriteFolders = nil }
    }
    private var cachedFavoriteFolders: MediaFolderIndex?

    /// Ignore removed favorites in the UI without erasing their membership on undo.
    var favoriteFolders: MediaFolderIndex {
        if let cachedFavoriteFolders { return cachedFavoriteFolders }
        var index = mediaFolders
        if !index.folders.isEmpty { index.retain(Set(entries.filter(\.favorite).map(\.id))) }
        cachedFavoriteFolders = index
        return index
    }
    private var groupsURL: URL { folder.appendingPathComponent(".dogsc-folders.json") }

    func setMediaFolders(_ index: MediaFolderIndex) throws {
        guard purpose == .favorites, index != mediaFolders else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: groupsURL, options: .atomic)
        mediaFolders = index
    }

    private var indexURL: URL { folder.appendingPathComponent(".dogsc-library.json") }

    nonisolated static func fileKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isSharedMedia(_ url: URL) -> Bool {
        fileKey(url.path).hasPrefix(fileKey(sharedMediaFolder.path) + "/")
    }

    nonisolated static func sharedMediaKind(_ url: URL) -> MediaAssetKind? {
        url.pathExtension.lowercased() == "svg" ? .image : MediaAssetKind.kind(forExtension: url.pathExtension)
    }

    func reload() {
        reloadGeneration &+= 1
        backgroundReloadTask?.cancel()
        backgroundReloadTask = nil
        favoriteKeys = nil
        favoriteQueries.removeAll(keepingCapacity: true)
        if purpose == .favorites {
            let index = (try? JSONDecoder().decode(MediaFolderIndex.self, from: Data(contentsOf: groupsURL))) ?? MediaFolderIndex()
            if index != mediaFolders { mediaFolders = index }
        }
        let result = Self.scanEntries(folder: folder, indexURL: indexURL, purpose: purpose)
        if result.loaded != entries { entries = result.loaded }
        if result.needsSave { save() }
    }

    /// Scans the catalog folder off the main thread for UI lifecycle hooks
    /// (e.g. panel appear) so disk enumeration never stalls editor launch.
    func reloadInBackground() {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let scanFolder = folder
        let scanIndexURL = indexURL
        let scanPurpose = purpose
        backgroundReloadTask?.cancel()
        backgroundReloadTask = Task.detached(priority: .utility) { [weak self] in
            let result = AssetLibrary.scanEntries(folder: scanFolder, indexURL: scanIndexURL, purpose: scanPurpose)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.reloadGeneration == generation else { return }
                self.backgroundReloadTask = nil
                self.favoriteKeys = nil
                self.favoriteQueries.removeAll(keepingCapacity: true)
                if result.loaded != self.entries { self.entries = result.loaded }
                if result.needsSave { self.save() }
            }
        }
    }

    private nonisolated static func scanEntries(
        folder: URL,
        indexURL: URL,
        purpose: Purpose
    ) -> (loaded: [Entry], needsSave: Bool) {
        let stored = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: indexURL))) ?? []
        var loaded = stored.map { entry in
            mapPaths(entry, purpose: purpose) { $0.hasPrefix("/") ? $0 : folder.appendingPathComponent($0).path }
        }
        let previous = loaded
        let known = Set(loaded.flatMap { [$0.path] + ($0.revisionPaths ?? []) }.map(Self.fileKey))
        for kind in [MediaAssetKind.animation, .image, .audio, .video] where purpose == .project {
            let directory = folder.appendingPathComponent(Self.subfolderName(for: kind), isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
            for file in files where !file.lastPathComponent.hasPrefix(".")
                && !known.contains(Self.fileKey(file.path)) && MediaAssetKind.kind(forExtension: file.pathExtension) != nil {
                let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                loaded.append(Entry(path: file.path, kind: MediaAssetKind.kind(forExtension: file.pathExtension) ?? kind,
                                    name: file.lastPathComponent, favorite: false, generated: true, addedAt: created))
            }
        }
        if purpose == .sharedMedia {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let file = files?.nextObject() as? URL {
                guard let kind = Self.sharedMediaKind(file), let values = try? file.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      !known.contains(Self.fileKey(file.path)) else { continue }
                loaded.append(Entry(path: file.path, kind: kind, name: file.lastPathComponent,
                                    favorite: false, generated: false))
            }
            loaded.removeAll { !$0.exists }
        }
        // AI files that were deleted in Finder leave the library; favourites
        // stay visible as missing so they can be relinked or removed.
        loaded.removeAll { $0.generated && !$0.favorite && !$0.exists }
        let needsSave = loaded != previous || (purpose != .project && !FileManager.default.fileExists(atPath: indexURL.path))
        return (loaded, needsSave)
    }

    private func save() {
        reloadGeneration &+= 1
        try? writeIndex(entries)
    }

    private func writeIndex(_ values: [Entry]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = folder.path + "/"
        let stored = values.map { entry in
            Self.mapPaths(entry, purpose: purpose) { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
        }
        try JSONEncoder().encode(stored).write(to: indexURL, options: .atomic)
    }

    private nonisolated static func mapPaths(_ entry: Entry, purpose: Purpose, using transform: (String) -> String) -> Entry {
        guard purpose != .favorites else { return entry }
        var copy = entry
        copy.path = transform(entry.path)
        copy.revisionPaths = entry.revisionPaths?.map(transform)
        copy.origin = entry.origin.map(transform)
        copy.copiedRoot = entry.copiedRoot.map(transform)
        return copy
    }

    private func entryIndex(referencing path: String) -> Int? {
        if entryIndexByFileKey == nil {
            var map: [String: Int] = [:]
            map.reserveCapacity(entries.count * 2)
            for (index, entry) in entries.enumerated() {
                let mainKey = Self.fileKey(entry.path)
                if map[mainKey] == nil { map[mainKey] = index }
                if let revisions = entry.revisionPaths {
                    for revision in revisions {
                        let key = Self.fileKey(revision)
                        if map[key] == nil { map[key] = index }
                    }
                }
            }
            entryIndexByFileKey = map
        }
        return entryIndexByFileKey?[Self.fileKey(path)]
    }

    func motionEntry(for path: String) -> Entry? {
        guard let index = entryIndex(referencing: path),
              entries.indices.contains(index),
              entries[index].kind == .animation else { return nil }
        return entries[index]
    }

    /// Publish metadata only after its file is ready, without dangling entries
    /// when writing the index fails.
    func publish(_ entry: Entry) throws {
        var next = entries
        if let index = next.firstIndex(where: { $0.id == entry.id }) { next[index] = entry }
        else { next.append(entry) }
        try writeIndex(next)
        entries = next
    }

    /// A file that was copied in still answers for the path it came from, so
    /// its tile in a project keeps showing a filled star.
    func isFavorite(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let path = favoriteLookupPath(path)
        if let hit = favoriteQueries[path] { return hit }
        if favoriteKeys == nil {
            favoriteKeys = Set(entries.filter(\.favorite).flatMap {
                ([$0.path] + ($0.revisionPaths ?? []) + [$0.origin].compactMap { $0 }).map(Self.fileKey)
            })
        }
        let result = favoriteKeys?.contains(Self.fileKey(path)) == true
        favoriteQueries[path] = result
        return result
    }

    private func favoriteLookupPath(_ path: String) -> String {
        guard purpose == .favorites, let local = Self.currentProject,
              path.hasPrefix(local.folder.path + "/"),
              let entry = local.entries.first(where: { ($0.revisionPaths?.first ?? $0.path) == path }),
              let origin = entry.origin, entries.contains(where: { $0.favorite && $0.path == origin }) else { return path }
        return origin
    }

    /// A favorite lives independently of the originating project. Other
    /// projects can reference a video in this catalog directly.
    func toggleFavorite(path: String, kind: MediaAssetKind, name: String) throws {
        let path = favoriteLookupPath(path)
        if let index = entries.firstIndex(where: { $0.references(path) || $0.origin == path }) {
            if entries[index].favorite { remove([entries[index].id]); return }
            entries[index].favorite.toggle()
            save()
            return
        }
        let root = folder.standardizedFileURL.path
        if URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(root + "/") {
            entries.append(Entry(path: path, kind: kind, name: name, favorite: true, generated: false))
        } else {
            let copy = try copyIntoLibrary(path: path, kind: kind, name: name)
            entries.append(Entry(path: copy.file.path, kind: kind, name: name, favorite: true, generated: false,
                                 origin: path, copiedRoot: copy.owned.path,
                                 remoteSource: Self.currentProject?.entries.first(where: { $0.path == path })?.remoteSource))
        }
        save()
    }

    /// Explicit project copies also collect relative HTML dependencies.
    func keepCopy(of source: URL, kind: MediaAssetKind, name: String, remote: RemoteSource? = nil) throws -> Entry {
        let path = source.standardizedFileURL.path
        if let remote, let existing = entries.first(where: {
            $0.kind == kind && $0.remoteSource?.sha256 == remote.sha256 && $0.exists
        }) { return existing }
        if let entry = entries.first(where: { $0.references(path) && $0.exists }) { return entry }
        if var entry = entries.first(where: { $0.origin == path }) {
            entry.path = entry.revisionPaths?.first ?? entry.path
            if entry.exists { return entry }
        }
        let inside = path.hasPrefix(folder.path + "/")
        let copy = inside ? (file: source, owned: source) : try copyIntoLibrary(path: path, kind: kind, name: name)
        let entry = Entry(path: copy.file.path, kind: kind, name: name, favorite: false, generated: true,
                          origin: inside ? nil : path, copiedRoot: inside ? nil : copy.owned.path, remoteSource: remote)
        do { try publish(entry) }
        catch {
            if !inside { try? FileManager.default.removeItem(at: copy.owned) }
            throw error
        }
        return entry
    }

    /// Clones the file into the library — free on one APFS volume. An HTML
    /// motion resolves its neighbours against its own folder, so the page and
    /// everything it references are mirrored under the smallest directory
    /// that contains them all; every relative URL then still resolves and the
    /// page itself is never rewritten.
    func copyIntoLibrary(path: String, kind: MediaAssetKind,
                         name: String, entryExtension: String? = nil) throws -> (file: URL, owned: URL) {
        let source = URL(fileURLWithPath: path).standardizedFileURL
        let destination = folder(for: kind)
        let base = Self.sanitized(((name as NSString).deletingPathExtension))
        let dependencies = kind == .animation ? Self.htmlDependencies(of: source) : []
        var partialCopy: URL?
        do {
            if kind == .image, source.pathExtension.lowercased() == "svg" {
                let target = Self.unused(in: destination, base: base, extension: "png")
                let image = try RemoteImageDownload.decoded(Data(contentsOf: source))
                try image.bytes.write(to: target, options: .withoutOverwriting)
                return (target, target)
            }
            guard !dependencies.isEmpty else {
                let target = Self.unused(in: destination, base: base, extension: entryExtension ?? source.pathExtension)
                try Self.clone(source, to: target)
                return (target, target)
            }
            let files = [source] + dependencies
            let root = Self.commonDirectory(of: files)
            let bundle = Self.unused(in: destination, base: base, extension: "")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
            partialCopy = bundle
            for file in dependencies {
                let target = bundle.appendingPathComponent(Self.relative(file, to: root))
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try Self.clone(file, to: target)
            }
            let original = bundle.appendingPathComponent(Self.relative(source, to: root))
            let parent = original.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let entry = entryExtension.map { Self.unused(in: parent,
                base: original.deletingPathExtension().lastPathComponent, extension: $0) } ?? original
            try Self.clone(source, to: entry)
            return (entry, bundle)
        } catch {
            if let partialCopy { try? FileManager.default.removeItem(at: partialCopy) }
            throw LibraryError.copyFailed(name: source.lastPathComponent, reason: appErrorDescription(error))
        }
    }

    private static func clone(_ source: URL, to target: URL) throws {
        if clonefile(source.path, target.path, 0) != 0 {
            try FileManager.default.copyItem(at: source, to: target)
        }
    }

    /// A name that is safe as one path component, and never empty.
    static func sanitized(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? appLocalized("素材") : cleaned
    }

    /// Never overwrites a file that is already there: " 2", " 3" and so on.
    private static func unused(in folder: URL, base: String, extension suffix: String) -> URL {
        func url(_ name: String) -> URL {
            let url = folder.appendingPathComponent(name)
            return suffix.isEmpty ? url : url.appendingPathExtension(suffix)
        }
        var candidate = url(base)
        var copy = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = url("\(base) \(copy)")
            copy += 1
        }
        return candidate
    }

    private static func relative(_ file: URL, to root: URL) -> String {
        file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
    }

    private static func commonDirectory(of files: [URL]) -> URL {
        var components = files[0].deletingLastPathComponent().pathComponents
        for file in files.dropFirst() {
            let other = file.deletingLastPathComponent().pathComponents
            var shared = 0
            while shared < min(components.count, other.count), components[shared] == other[shared] { shared += 1 }
            components = Array(components.prefix(shared))
        }
        return URL(fileURLWithPath: "/" + components.dropFirst().joined(separator: "/"), isDirectory: true)
    }

    /// Local files an HTML motion references, followed through nested pages,
    /// stylesheets and scripts — the same shapes the project importer moves.
    private static func htmlDependencies(of url: URL, visited: Set<String> = [], found: Set<String> = []) -> [URL] {
        guard found.count < 200,
              ["dmhtml", "html", "htm", "css", "js", "mjs"].contains(url.pathExtension.lowercased()),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let expression = try? NSRegularExpression(pattern: #"[\"']([^\"'\n]+)[\"']|url\(\s*([^\s\)]+)\s*\)"#)
        else { return [] }
        var visited = visited; visited.insert(url.path)
        var found = found
        var result: [URL] = []
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let range = match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1)
            guard let swiftRange = Range(range, in: text) else { continue }
            let value = String(text[swiftRange])
            guard !value.hasPrefix("#"),
                  let dependency = URL(string: value, relativeTo: url.deletingLastPathComponent())?.absoluteURL,
                  dependency.isFileURL else { continue }
            let file = URL(fileURLWithPath: dependency.path).standardizedFileURL
            guard !visited.contains(file.path), !found.contains(file.path),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            found.insert(file.path)
            result.append(file)
            let nested = htmlDependencies(of: file, visited: visited, found: found)
            for item in nested { found.insert(item.path) }
            result += nested
        }
        return result
    }

    func addGenerated(_ url: URL) {
        guard let kind = MediaAssetKind.kind(forExtension: url.pathExtension) else { return }
        if let index = entries.firstIndex(where: { $0.references(url.path) }) {
            entries[index].generated = true
        } else {
            entries.append(Entry(path: url.path, kind: kind, name: url.lastPathComponent, favorite: false, generated: true))
        }
        save()
    }

    func remove(_ id: UUID) { remove([id]) }

    /// Other projects can link to favorite videos even while closed. Keep
    /// those files and their origin mappings so starring again reuses them.
    func remove(_ ids: Set<UUID>) {
        let removed = entries.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        var trashed: [String: URL] = [:]
        for entry in removed {
            if purpose == .favorites, entry.kind == .video { continue }
            for owned in entry.ownedFiles {
                var restored: NSURL?
                try? FileManager.default.trashItem(at: owned, resultingItemURL: &restored)
                if let url = restored as URL? { trashed[owned.path] = url }
            }
        }
        entries = entries.compactMap { entry in
            guard ids.contains(entry.id) else { return entry }
            guard purpose == .favorites, entry.kind == .video else { return nil }
            var retained = entry
            retained.favorite = false
            return retained
        }
        lastRemoval = Removal(entries: removed, trashed: trashed)
        save()
    }

    /// Puts the last removal back, files included, so a mistaken Delete costs
    /// one click rather than a trip to the Trash.
    func undoLastRemoval() {
        guard let removal = lastRemoval else { return }
        lastRemoval = nil
        for (original, trashed) in removal.trashed {
            let target = URL(fileURLWithPath: original)
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: trashed, to: target)
        }
        for entry in removal.entries {
            if let i = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[i].favorite = entry.favorite
            } else {
                entries.append(entry)
            }
        }
        save()
    }

    func forgetLastRemoval() { lastRemoval = nil }
}
