import Darwin
import Foundation

extension Notification.Name {
    static let clearPreparedVideoCache = Self("DogSC.clearPreparedVideoCache")
    static let reclaimedPreparedVideoSpace = Self("DogSC.reclaimedPreparedVideoSpace")
    static let preparedVideoCacheSizeChanged = Self("DogSC.preparedVideoCacheSizeChanged")
}

/// A path alone cannot identify a project. Recreating a package at the same
/// path must not let a late writer publish pictures from the deleted package.
struct PreparedVideoOwner: Codable, Hashable, Sendable {
    let path: String
    private let volume: UInt64
    private let inode: UInt64

    init?(_ url: URL?) {
        guard let url, url.isFileURL else { return nil }
        let package = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: package.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let volume = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        path = package.path
        self.volume = volume.uint64Value
        self.inode = inode.uint64Value
    }

    var exists: Bool { PreparedVideoOwner(URL(fileURLWithPath: path)) == self }

    func isSameDirectory(as other: Self) -> Bool {
        volume == other.volume && inode == other.inode
    }

    // Index keys only. A project path is always absolute, so these two
    // namespaces cannot collide. The old primary key remains readable.
    fileprivate var undoSlot: String { "undo:" + path }
    fileprivate var movieSlots: [String] { [path, undoSlot] }
}

/// All file access is performed on the preparation actor or a utility task.
/// Only finished, immutable video is published here. Temporary hard links in
/// the export workspace let deletion/eviction proceed even during delivery.
struct PreparedVideoVault: Sendable {
    static let limitKey = "DogSC.exportCacheGB"
    static let defaultGB = 0
    static let limits = [defaultGB, 1, 2, 4, 8, 16, 32, 64, 128, 256]
    static let customRange = 1...65_536
    static func normalizedLimit(_ value: Int) -> Int {
        customRange.contains(value) ? value : defaultGB
    }
    static func customLimit(_ text: String) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(digits), customRange.contains(value) else { return nil }
        return value
    }
    static let application: Self? = {
        guard let id = Bundle.main.bundleIdentifier, ["cn.laogou.dogsc", "cn.laogou.dogsc.dev"].contains(id),
              let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return Self(root: base.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("PreparedVideo", isDirectory: true))
    }()

    let root: URL
    private let fixedLimit: UInt64?
    private let capacity: @Sendable (URL) -> UInt64?
    init(root: URL, byteLimit: UInt64? = nil,
         capacity: @escaping @Sendable (URL) -> UInt64? = PreparedVideoDirectory.availableBytes) {
        self.root = root
        self.fixedLimit = byteLimit
        self.capacity = capacity
    }

    // A ceiling on actual retained files, not a reservation. Switching to a
    // smaller delivery profile never shrinks another project's allowance.
    static let automaticCeiling = 32 * PreparedVideoBudget.gb
    static func limitBytes(_ value: Int) -> UInt64 {
        let gb = normalizedLimit(value)
        return gb == defaultGB ? automaticCeiling : UInt64(gb) * PreparedVideoBudget.gb
    }
    private var byteLimit: UInt64 {
        fixedLimit ?? Self.limitBytes(UserDefaults.standard.integer(forKey: Self.limitKey))
    }

    func freeBytes() -> UInt64? {
        guard let cache = capacity(root),
              let scratch = capacity(FileManager.default.temporaryDirectory) else { return nil }
        return min(cache, scratch)
    }

    struct Inventory: Sendable {
        let generation: UUID
        let pieces: [String: PreparedVideoLayout]
        let movieID: String?
        let sections: [String: PreparedVideoLayout]
        var previousID: String?
        var previousSections: [String: PreparedVideoLayout] = [:]
        var fingerprintOrigin: PreparedVideoOwner?
        var history: [String: PreparedVideoLayout] {
            pieces.merging(sections) { old, _ in old }.merging(previousSections) { old, _ in old }
        }
    }
    private struct Record: Codable, Equatable {
        var owner: PreparedVideoOwner
        let layout: PreparedVideoLayout
        let version: EditorMediaFileVersion
        // Only explicitly requested ranges go to the monitor. Old entries
        // decode without this field and still work for normal exports.
        var monitor: [Range<Int>]?
        var used: Date
        var size: UInt64 { version.fileSize ?? 0 }
    }
    // A current movie and, when there is space, its last visual revision.
    // The undo slot never reserves capacity against an active project.
    // A validated sample table lets this file double as editable fragments.
    private struct Movie: Codable, Equatable {
        var owner: PreparedVideoOwner
        let id: String
        let version: EditorMediaFileVersion
        let sections: [String: PreparedVideoLayout]?
        // Fine-grained movie sections have different keys from their source
        // pieces. Remember which standalone copies are safe to drop together.
        var coveredPieceIDs: [String]?
        var used: Date
        var size: UInt64 { version.fileSize ?? 0 }
    }
    private struct Index: Codable, Equatable {
        var generation = UUID()
        // Clearing other projects must revoke their late writers without
        // invalidating an open export or monitor render for the kept owner.
        struct KeptWriter: Codable, Equatable {
            let owner: PreparedVideoOwner
            let generation: UUID
        }
        var keptWriter: KeptWriter?
        func generation(for owner: PreparedVideoOwner) -> UUID {
            if let keptWriter, keptWriter.owner.isSameDirectory(as: owner) { return keptWriter.generation }
            return generation
        }
        func accepts(_ token: UUID, for owner: PreparedVideoOwner?) -> Bool {
            if let owner { return generation(for: owner) == token }
            return generation == token
        }
        var entries: [String: Record] = [:]
        var movies: [String: Movie] = [:]
        // Preserve the namespace used to hash existing pictures and mixes
        // across renames. This path is never opened or used for validation.
        var origins: [String: PreparedVideoOwner] = [:]
        var pictureSize: UInt64 { entries.values.reduce(0) { $0 &+ $1.size } }
        var size: UInt64 { movies.values.reduce(pictureSize) { $0 &+ $1.size } }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            generation = try c.decode(UUID.self, forKey: .generation)
            keptWriter = try c.decodeIfPresent(KeptWriter.self, forKey: .keptWriter)
            // Older indices also contain the last project's "expansion".
            // Ignore it without invalidating the generation or its files.
            entries = try c.decode([String: Record].self, forKey: .entries)
            // Versions before final-movie preparation stored only fragments.
            movies = try c.decodeIfPresent([String: Movie].self, forKey: .movies) ?? [:]
            origins = try c.decodeIfPresent([String: PreparedVideoOwner].self, forKey: .origins) ?? [:]
        }

        func origin(for owner: PreparedVideoOwner) -> PreparedVideoOwner? {
            guard let origin = origins[owner.path], origin.isSameDirectory(as: owner) else { return nil }
            return origin
        }
    }

    private func file(_ id: String) -> URL { root.appendingPathComponent(id + ".mp4") }
    private func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Lock only the small index and directory operations, never a render,
    /// playback or project serialization. Only digest-named files under our
    /// private directory can be unlinked, even if the index is damaged.
    private func transaction<T>(_ body: (inout Index) throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(fd, LOCK_UN) }
        let url = root.appendingPathComponent("index.plist")
        let decoded = try? PropertyListDecoder().decode(Index.self, from: Data(contentsOf: url))
        var index = decoded ?? Index()
        if decoded == nil {
            // A removed or unreadable index cannot be used to recover a hit.
            try sweep(keeping: [])
        }
        for (id, record) in index.entries {
            if !validID(id) || !record.layout.isValid || record.size == 0 || record.size > 8_000_000_000 {
                try discard(id, from: &index)
            }
        }
        for (path, movie) in index.movies {
            if !movie.owner.movieSlots.contains(path) || !validID(movie.id) || index.entries[movie.id] != nil ||
                movie.size == 0 || !movie.owner.exists ||
                movie.version != EditorMediaFileVersion(url: file(movie.id)) {
                try discardMovie(path, from: &index)
            }
        }
        let result = try body(&index)
        guard index != decoded else { return result }
        if !index.origins.isEmpty {
            let active = Set(index.entries.values.map(\.owner.path)).union(index.movies.values.map(\.owner.path))
            index.origins = index.origins.filter { active.contains($0.key) }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(index).write(to: url, options: .atomic)
        let total = index.size
        if total != decoded?.size, root == Self.application?.root {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .preparedVideoCacheSizeChanged, object: total)
            }
        }
        return result
    }

    private func sweep(keeping ids: Set<String>) throws {
        let fm = FileManager.default
        for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where url.pathExtension == "mp4" {
            let id = url.deletingPathExtension().lastPathComponent
            if validID(id), !ids.contains(id) { try unlinkFile(id) }
        }
    }

    private func unlinkFile(_ id: String) throws {
        // A locked or read-only file must not disappear from accounting.
        if validID(id), unlink(file(id).path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func discard(_ id: String, from index: inout Index) throws {
        try unlinkFile(id)
        index.entries.removeValue(forKey: id)
    }

    private func discardMovie(_ path: String, from index: inout Index) throws {
        guard let movie = index.movies[path] else { return }
        if index.entries[movie.id] == nil { try unlinkFile(movie.id) }
        index.movies.removeValue(forKey: path)
    }

    /// Do not evict a piece of the current export to make room for another
    /// piece of the very same export. Large projects can be partially ready.
    private func trim(_ index: inout Index, reserving bytes: UInt64 = 0, protecting ids: Set<String> = [],
                      ceiling: UInt64 = .max, preferring owner: PreparedVideoOwner? = nil) throws -> Bool {
        let quota = byteLimit
        let limit = min(quota, ceiling)
        guard bytes <= limit else { return false }
        // A smaller manual cap can make the whole MP4
        // ineligible. Keep the reusable fragments instead of evicting
        // them first and then discovering the MP4 still cannot fit.
        if ids.isEmpty {
            for (slot, movie) in index.movies where movie.size > quota {
                try discardMovie(slot, from: &index)
            }
        }
        var size = index.size
        let countLimit = 2_048 - (bytes == 0 ? 0 : 1)
        let target = limit - bytes
        var count = index.entries.count + index.movies.count
        if size <= target, count <= countLimit { return true }

        // Reclaim optional undo versions first, unless one of their
        // sections is the only copy being read for this export.
        let previous = index.movies.filter { $0.key == $0.value.owner.undoSlot }
        for (slot, movie) in previous.sorted(by: { $0.value.used < $1.value.used }) {
            if movie.sections?.keys.contains(where: { ids.contains($0) && index.entries[$0] == nil }) == true { continue }
            try discardMovie(slot, from: &index)
            size -= movie.size
            count -= 1
            if size <= target, count <= countLimit { return true }
        }

        // Compact duplicated runs before touching another project's cache.
        // A standalone piece may still be the only requested layout during
        // an active render. Leave its protection to the normal LRU below.
        for movie in index.movies.values.sorted(by: { $0.used < $1.used }) where movie.size <= target {
            for id in movie.coveredPieceIDs ?? [] where !ids.contains(id) {
                guard let entry = index.entries[id], entry.owner == movie.owner else { continue }
                try discard(id, from: &index)
                size -= entry.size
                count -= 1
            }
            if size <= target, count <= countLimit { return true }
        }

        // A compacted movie can be the ONLY remaining copy of many
        // requested pictures. Evict redundant copies first, then use LRU
        // across both kinds of files without dropping a protected interval.
        struct Victim {
            let key: String
            let owner: PreparedVideoOwner
            let movie: Bool
            let size: UInt64
            let used: Date
            let redundant: Bool
        }
        var victims: [Victim] = []
        // Use actual reads/writes, including protected pieces, to rank the
        // whole project. A read-only settings preview never touches 'used'.
        var lastUse: [PreparedVideoOwner: Date] = [:]
        var backedByProtectedMovie = Set<String>()
        for (path, movie) in index.movies {
            lastUse[movie.owner] = max(lastUse[movie.owner] ?? .distantPast, movie.used)
            let sections = movie.sections ?? [:]
            if sections.keys.contains(where: { ids.contains($0) && index.entries[$0] == nil }) {
                backedByProtectedMovie.formUnion(sections.keys)
            } else {
                let redundant = !sections.isEmpty && sections.keys.allSatisfy { index.entries[$0] != nil }
                victims.append(Victim(key: path, owner: movie.owner, movie: true, size: movie.size,
                                      used: movie.used, redundant: redundant))
            }
        }
        for (id, record) in index.entries {
            lastUse[record.owner] = max(lastUse[record.owner] ?? .distantPast, record.used)
            let redundant = backedByProtectedMovie.contains(id)
            if redundant || !ids.contains(id) {
                victims.append(Victim(key: id, owner: record.owner, movie: false, size: record.size,
                                      used: record.used, redundant: redundant))
            }
        }
        guard size - victims.reduce(0, { $0 + $1.size }) <= target,
              count - victims.count <= countLimit else { return false }
        if let owner { lastUse[owner] = .distantFuture }
        victims.sort {
            if $0.redundant != $1.redundant { return $0.redundant }
            let lhs = lastUse[$0.owner] ?? $0.used
            let rhs = lastUse[$1.owner] ?? $1.used
            if lhs != rhs { return lhs < rhs }
            return $0.used < $1.used
        }
        for victim in victims {
            if size <= target, count <= countLimit { break }
            if victim.movie { try discardMovie(victim.key, from: &index) }
            else { try discard(victim.key, from: &index) }
            size -= victim.size
            count -= 1
        }
        return true
    }

    /// Reading the atomically replaced index is sufficient for a provisional
    /// count. A settings preview must not reserve, promote or evict any files.
    func previewInventory(for owner: PreparedVideoOwner) throws -> Inventory {
        let url = root.appendingPathComponent("index.plist")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Inventory(generation: UUID(), pieces: [:], movieID: nil, sections: [:])
        }
        let index = try PropertyListDecoder().decode(Index.self, from: Data(contentsOf: url))
        var pieces: [String: PreparedVideoLayout] = [:]
        for (id, record) in index.entries where record.owner == owner && record.layout.monitor == nil {
            try Task.checkCancellation()
            guard validID(id), record.layout.isValid, record.size > 0,
                  record.version == EditorMediaFileVersion(url: file(id)) else { continue }
            pieces[id] = record.layout
        }
        func checked(_ slot: String) -> Movie? {
            guard let movie = index.movies[slot], movie.owner == owner, validID(movie.id),
                  index.entries[movie.id] == nil, movie.size > 0, index.size <= byteLimit,
                  movie.version == EditorMediaFileVersion(url: file(movie.id)) else { return nil }
            return movie
        }
        let movie = checked(owner.path), previous = checked(owner.undoSlot)
        return Inventory(generation: index.generation(for: owner), pieces: pieces,
                         movieID: movie?.id, sections: movie?.sections ?? [:],
                         previousID: previous?.id, previousSections: previous?.sections ?? [:],
                         fingerprintOrigin: index.origin(for: owner))
    }

    func inventory(for owner: PreparedVideoOwner) throws -> Inventory {
        try transaction { index in
            for (id, record) in index.entries where record.owner.path == owner.path && record.owner != owner {
                try discard(id, from: &index)
            }
            _ = try trim(&index, preferring: owner)
            let movie = index.movies[owner.path], previous = index.movies[owner.undoSlot]
            return Inventory(generation: index.generation(for: owner),
                pieces: index.entries.filter { $0.value.owner == owner && $0.value.layout.monitor == nil }.mapValues(\.layout),
                movieID: movie?.id, sections: movie?.sections ?? [:],
                previousID: previous?.id, previousSections: previous?.sections ?? [:],
                fingerprintOrigin: index.origin(for: owner))
        }
    }

    /// Reclaim expendable files only when a pending write needs it. A
    /// lease or clone may still own the blocks, so never credit the amount
    /// unlinked against the next write without measuring again.
    func makeSpace(for required: UInt64, protecting ids: Set<String>, generation: UUID,
                   owner: PreparedVideoOwner? = nil) throws -> Bool {
        guard let free = freeBytes() else { return false }
        if free >= required { return true }
        return try transaction { index in
            guard index.accepts(generation, for: owner), let available = freeBytes() else { return false }
            if available >= required { return true }
            let deficit = required - available
            let size = index.size
            // Don't evict every other project for a job that couldn't
            // start even on an empty cache.
            guard deficit <= size else { return false }
            _ = try trim(&index, protecting: ids, ceiling: size - deficit, preferring: owner)
            return (freeBytes() ?? 0) >= required
        }
    }

    func matches(_ keys: [PreparedVideoKey], directory: PreparedVideoDirectory) throws -> [Int: PreparedVideoFile] {
        try transaction { index in
            let now = Date()
            var result: [Int: PreparedVideoFile] = [:]
            var leasedMovies: [URL: PreparedVideoFile] = [:]
            for key in keys {
                try Task.checkCancellation()
                let address = key.read
                if let record = index.entries[address.id], record.version != EditorMediaFileVersion(url: file(address.id)) {
                    try discard(address.id, from: &index)
                }
                let stored: URL
                let embedded: Bool
                if let record = index.entries[address.id], record.owner == key.owner, record.layout == address.layout {
                    stored = file(address.id)
                    embedded = false
                    index.entries[address.id]?.used = now
                } else if let owner = key.owner,
                          let slot = owner.movieSlots.first(where: { index.movies[$0]?.sections?[address.id] == address.layout }),
                          let movie = index.movies[slot], movie.owner == owner {
                    stored = file(movie.id)
                    if let lease = leasedMovies[stored] {
                        result[key.span.firstFrame] = PreparedVideoFile(section: key.span, in: lease,
                            storedFirstFrame: address.layout.first)
                        continue
                    }
                    embedded = true
                    if movie.used != now { index.movies[slot]?.used = now }
                } else { continue }
                let link = directory.url.appendingPathComponent(UUID().uuidString + ".mp4")
                try FileManager.default.linkItem(at: stored, to: link)
                let lease = PreparedVideoFile(directory: directory, span: key.span, url: link,
                                              embedded: embedded, storedFirstFrame: address.layout.first)
                guard lease.isIntact else { continue }
                if embedded { leasedMovies[stored] = lease }
                result[key.span.firstFrame] = lease
            }
            return result
        }
    }

    func store(_ piece: PreparedVideoFile, for key: PreparedVideoKey, generation: UUID,
               protecting ids: Set<String>, forMonitor: Bool = false) throws -> Bool {
        try publish(piece, for: key, generation: generation, protecting: ids, forMonitor: forMonitor) == .stored
    }

    enum Publication { case stored, invalidated, atLimit }

    func publish(_ piece: PreparedVideoFile, for key: PreparedVideoKey, generation: UUID,
                 protecting ids: Set<String>, forMonitor: Bool = false) throws -> Publication {
        guard let owner = key.owner, validID(key.id), let size = piece.version.fileSize, size > 0 else { return .invalidated }
        return try transaction { index in
            try Task.checkCancellation()
            guard generation == index.generation(for: owner), owner.exists, piece.isIntact else { return .invalidated }
            if let old = index.entries[key.id], old.owner == owner,
               old.version == EditorMediaFileVersion(url: file(key.id)) {
                if forMonitor { index.entries[key.id]?.monitor = [key.span.frames] }
                return .stored
            }
            try discard(key.id, from: &index)
            guard try trim(&index, reserving: size, protecting: ids, preferring: owner) else { return .atLimit }
            let destination = file(key.id)
            try FileManager.default.linkItem(at: piece.url, to: destination)
            index.entries[key.id] = Record(owner: owner, layout: key.layout,
                                           version: EditorMediaFileVersion(url: destination),
                                           monitor: forMonitor ? [piece.span.frames] : nil, used: Date())
            return .stored
        }
    }

    struct MonitorRecord: Sendable {
        let layout: PreparedVideoLayout
        let ranges: [Range<Int>]
    }

    func monitorRecords(for owner: PreparedVideoOwner) throws -> [String: MonitorRecord] {
        let url = root.appendingPathComponent("index.plist")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let index = try PropertyListDecoder().decode(Index.self, from: Data(contentsOf: url))
        var result: [String: MonitorRecord] = [:]
        for (id, entry) in index.entries where entry.owner == owner {
            guard let ranges = entry.monitor, validID(id), entry.layout.isValid,
                  entry.layout.fps == TimelinePreviewRange.fps else { continue }
            let first = entry.layout.first
            let span = first..<(first + entry.layout.count)
            let visible = ranges.map { $0.clamped(to: span) }.filter { !$0.isEmpty }
            if !visible.isEmpty { result[id] = .init(layout: entry.layout, ranges: visible) }
        }
        return result
    }

    func clearMonitor(_ removals: [String: [Range<Int>]], owner: PreparedVideoOwner) throws {
        try transaction { index in
            for (id, ranges) in removals {
                guard let entry = index.entries[id], entry.owner == owner, let spans = entry.monitor else { continue }
                let remaining = TimelinePreviewRange.subtract(ranges, from: spans)
                if remaining.isEmpty { try discard(id, from: &index) }
                else { index.entries[id]?.monitor = remaining }
            }
        }
    }

    func hasRoomForMovie(bytes: UInt64, generation: UUID, owner: PreparedVideoOwner? = nil) throws -> Bool {
        try transaction { index in
            if let owner, !index.accepts(generation, for: owner) { throw CancellationError() }
            return index.accepts(generation, for: owner) && bytes <= byteLimit
        }
    }

    func movie(for key: PreparedMovieKey, directory: PreparedVideoDirectory, audioOnly: Bool = false) throws -> PreparedVideoFile? {
        try transaction { index in
            for slot in key.owner.movieSlots {
                guard let movie = index.movies[slot], movie.owner == key.owner else { continue }
                if audioOnly {
                    guard let sections = movie.sections, key.matchesSoundtrack(movieID: movie.id, sections: sections)
                    else { continue }
                } else if movie.id != key.id { continue }
                let link = directory.url.appendingPathComponent(UUID().uuidString + ".mp4")
                try FileManager.default.linkItem(at: file(movie.id), to: link)
                index.movies[slot]?.used = Date()
                if !audioOnly, slot == key.owner.undoSlot {
                    let restored = index.movies[slot]
                    index.movies[slot] = index.movies[key.owner.path]
                    index.movies[key.owner.path] = restored
                }
                return PreparedVideoFile(directory: directory, span: key.span, url: link)
            }
            return nil
        }
    }

    func storeMovie(_ movie: PreparedVideoFile, index table: PreparedMovieIndex, generation: UUID,
                    compactAfter: UInt64) throws -> Bool {
        let key = table.key
        guard validID(key.id), let bytes = movie.version.fileSize, bytes > 0, key.span == movie.span else { return false }
        return try transaction { index in
            try Task.checkCancellation()
            let limit = byteLimit
            guard index.generation(for: key.owner) == generation, bytes <= limit,
                  table.sections != nil || index.pictureSize <= limit - bytes,
                  index.entries[key.id] == nil, key.owner.exists, movie.isIntact else { return false }
            if key.owner.movieSlots.contains(where: { index.movies[$0]?.id == key.id }) { return true }
            let destination = file(key.id)
            try unlinkFile(key.id)
            try FileManager.default.linkItem(at: movie.url, to: destination)
            var committed = false
            defer { if !committed { try? unlinkFile(key.id) } }
            // Move metadata, never copy another movie or raise the quota.
            // A remix of identical pictures does not displace the undo cut.
            if let current = index.movies[key.owner.path], current.sections != nil, current.sections != table.sections {
                try discardMovie(key.owner.undoSlot, from: &index)
                index.movies[key.owner.undoSlot] = index.movies.removeValue(forKey: key.owner.path)
            } else {
                try discardMovie(key.owner.path, from: &index)
            }
            // The estimate only controls duplicate pictures for this project.
            // Never discard an unrelated movie just because this estimate fell.
            let projectBytes = index.entries.values.reduce(bytes) { total, entry in
                entry.owner == key.owner ? total + entry.size : total
            }
            if projectBytes > compactAfter || index.size > limit - bytes {
                for (id, layout) in table.coveredPieces where index.entries[id]?.owner == key.owner
                    && index.entries[id]?.layout == layout && index.entries[id]?.monitor == nil {
                    try discard(id, from: &index)
                }
            }
            guard try trim(&index, reserving: bytes, preferring: key.owner) else { return false }
            let covered = table.coveredPieces.compactMap { id, layout in
                index.entries[id]?.owner == key.owner && index.entries[id]?.layout == layout ? id : nil
            }
            index.movies[key.owner.path] = Movie(owner: key.owner, id: key.id,
                version: EditorMediaFileVersion(url: destination), sections: table.sections,
                coveredPieceIDs: covered.isEmpty ? nil : covered, used: Date())
            committed = true
            return true
        }
    }

    @discardableResult
    func maintain(preferring owner: PreparedVideoOwner? = nil) throws -> UInt64 {
        guard FileManager.default.fileExists(atPath: root.path) else { return 0 }
        return try transaction { index in
            var live: [PreparedVideoOwner: Bool] = [:]
            for (id, record) in index.entries {
                if live[record.owner] == nil { live[record.owner] = record.owner.exists }
                if live[record.owner] == false || record.version != EditorMediaFileVersion(url: file(id)) {
                    try discard(id, from: &index)
                }
            }
            _ = try trim(&index, preferring: owner)
            var keep = Set(index.entries.keys)
            keep.formUnion(index.movies.values.map(\.id))
            try sweep(keeping: keep)
            return index.size
        }
    }

    /// A same-directory rename is a single filesystem operation. Keep it
    /// under the index lock so maintenance cannot see the old movie as
    /// orphaned between the rename and publication of its new owner.
    func renamePackage(_ source: PreparedVideoOwner, to destination: URL, move: () throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: root.path) else { return try move() }
        var attempted = false
        var moved = false
        do {
            try transaction { index in
                attempted = true
                try move()
                moved = true
                guard let target = PreparedVideoOwner(destination), target.isSameDirectory(as: source),
                      target.path != source.path else { return }
                let origin = index.origin(for: source) ?? source
                index.origins.removeValue(forKey: source.path)
                index.origins[target.path] = origin == target ? nil : origin
                for (id, record) in index.entries where record.owner == source {
                    index.entries[id]?.owner = target
                }
                for (old, new) in zip(source.movieSlots, target.movieSlots) {
                    guard index.movies[old]?.owner == source, var movie = index.movies.removeValue(forKey: old)
                    else { continue }
                    movie.owner = target
                    index.movies[new] = movie
                }
            }
        } catch {
            // A cache failure must never block a rename, duplicate it, or
            // report a failed save after the package has actually moved.
            if !attempted { return try move() }
            if !moved { throw error }
        }
    }

    func remove(_ owner: PreparedVideoOwner) throws {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try transaction { index in
            for slot in owner.movieSlots where index.movies[slot]?.owner == owner {
                try discardMovie(slot, from: &index)
            }
            for (id, record) in index.entries where record.owner == owner {
                try discard(id, from: &index)
            }
            _ = try trim(&index)
        }
    }

    struct Usage: Equatable, Sendable {
        let total: UInt64
        let current: UInt64
        let free: UInt64?
        var other: UInt64 { total - current }
    }

    // Settings refreshes as new sections arrive. Do not run eviction or
    // touch timestamps for a read-only breakdown.
    func usage(for owner: PreparedVideoOwner?) throws -> Usage {
        let url = root.appendingPathComponent("index.plist")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Usage(total: 0, current: 0, free: capacity(root.deletingLastPathComponent()))
        }
        let index = try PropertyListDecoder().decode(Index.self, from: Data(contentsOf: url))
        let pictures = index.entries.values.reduce(UInt64(0)) { $0 + ($1.owner == owner ? $1.size : 0) }
        let current = index.movies.values.reduce(pictures) { $0 + ($1.owner == owner ? $1.size : 0) }
        return Usage(total: index.size, current: current, free: freeBytes())
    }

    func removeAll(except owner: PreparedVideoOwner? = nil) throws {
        try transaction { index in
            if let owner {
                guard owner.exists else { throw CocoaError(.fileNoSuchFile) }
                index.keptWriter = .init(owner: owner, generation: index.generation(for: owner))
                index.generation = UUID()
                index.entries = index.entries.filter { $0.value.owner == owner }
                index.movies = index.movies.filter { $0.value.owner == owner }
            } else {
                index = Index()
            }
            try sweep(keeping: Set(index.entries.keys).union(index.movies.values.map(\.id)))
        }
    }
}
