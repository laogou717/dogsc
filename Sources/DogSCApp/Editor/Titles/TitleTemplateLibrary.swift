import Foundation
import Observation

/// A small first line indexes each file without loading its media. A failed
/// write, an unreadable sibling or a renamed import can't destroy the catalog.
@MainActor @Observable
final class TitleTemplateLibrary {
    static let shared = TitleTemplateLibrary(root: URL.applicationSupportDirectory
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "DogSC", isDirectory: true)
        .appendingPathComponent("Titles", isDirectory: true))

    struct Header: Codable, Equatable, Sendable {
        let version: Int
        let name: String
        let duration: Double
        let primary: Bool
        let count: Int
        let scripts: Bool
        let singleDesign: Bool
        let titleLane: Bool
        let digest: String

        init(_ template: TitleTemplate, bytes: Data) {
            version = 1
            name = template.name
            duration = template.duration
            primary = template.primary != nil
            count = template.itemCount
            scripts = template.hasScripts
            singleDesign = template.isSingleDesign
            titleLane = template.motions.first.map { $0.design != nil } ?? (template.stickers.first?.titleCard != nil)
            digest = EditorStickerLibrary.digest(bytes)
        }
    }
    struct Entry: Equatable, Identifiable, Sendable {
        let id: UUID
        let header: Header
        var name: String { header.name }
        var digest: String { header.digest }
    }

    let root: URL
    private(set) var entries: [Entry] = []
    private(set) var unreadable = false

    init(root: URL) {
        self.root = root
        reload()
    }

    private func file(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString).appendingPathExtension(TitleTemplate.fileExtension)
    }

    private nonisolated static func header(_ first: Data) throws -> Header {
        guard let index = first.firstIndex(of: 10), index < 4096 else { throw TitleIssue.invalidTemplate }
        struct Version: Decodable { let version: Int }
        let info = first[..<index]
        guard try JSONDecoder().decode(Version.self, from: info).version == 1 else { throw TitleIssue.version }
        let h = try JSONDecoder().decode(Header.self, from: info)
        guard (1...64).contains(h.name.count), h.name.utf8.count <= 1024,
              !h.name.contains(where: \.isNewline), h.duration > 0, h.duration <= 600.000_001, (1...96).contains(h.count),
              h.digest.count == 64, h.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw TitleIssue.invalidTemplate }
        return h
    }

    func reload() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { entries = []; unreadable = false; return }
        var found: [(Date, Entry)] = []
        unreadable = false
        do {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                      options: .skipsHiddenFiles)
            for url in children where url.pathExtension == TitleTemplate.fileExtension {
                do {
                    let facts = try url.resourceValues(forKeys: keys)
                    guard facts.isRegularFile == true, facts.isSymbolicLink != true,
                          let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
                        throw TitleIssue.invalidTemplate
                    }
                    let stream = try FileHandle(forReadingFrom: url)
                    defer { try? stream.close() }
                    let header = try Self.header(stream.read(upToCount: 4096) ?? Data())
                    found.append((facts.contentModificationDate ?? .distantPast, Entry(id: id, header: header)))
                } catch { unreadable = true }
            }
        } catch { unreadable = true }
        entries = found.sorted { $0.0 > $1.0 }.map(\.1)
    }

    nonisolated static func decode(_ bytes: Data) throws -> (Header, TitleTemplate) {
        guard bytes.count <= TitleTemplate.maximumBytes else { throw TitleIssue.tooLarge }
        let h = try header(bytes)
        guard let i = bytes.firstIndex(of: 10) else { throw TitleIssue.invalidTemplate }
        let body = Data(bytes[(i + 1)...])
        guard h.digest == EditorStickerLibrary.digest(body) else { throw TitleIssue.invalidTemplate }
        let template = try JSONDecoder().decode(TitleTemplate.self, from: body)
        guard h.name == template.name, h.count == template.itemCount, h.primary == (template.primary != nil),
              h == Header(template, bytes: body) else { throw TitleIssue.invalidTemplate }
        try template.check()
        return (h, template)
    }

    nonisolated static func encode(_ template: TitleTemplate) throws -> (Header, Data) {
        try template.check()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(template)
        let header = Header(template, bytes: data)
        var bytes = try encoder.encode(header)
        bytes.append(10)
        bytes.append(data)
        guard bytes.count <= TitleTemplate.maximumBytes else { throw TitleIssue.tooLarge }
        return (header, bytes)
    }

    nonisolated static func read(_ url: URL) throws -> (Header, TitleTemplate) {
        try decode(TitleTemplate.boundedFile(url, limit: TitleTemplate.maximumBytes))
    }

    func entry(_ id: UUID) throws -> Entry {
        guard let value = entries.first(where: { $0.id == id }) else { throw TitleIssue.changed }
        return value
    }

    func load(_ entry: Entry) async throws -> TitleTemplate {
        let url = file(entry.id)
        let (h, template) = try await Task.detached(priority: .userInitiated) { try Self.read(url) }.value
        try Task.checkCancellation()
        guard h == entry.header, try self.entry(entry.id) == entry else { throw TitleIssue.changed }
        return template
    }

    func uniqueName(_ name: String, except id: UUID? = nil) -> String {
        let others = Set(entries.lazy.filter { $0.id != id }.map { $0.name.lowercased() })
        var proposed = name
        var number = 2
        while others.contains(proposed.lowercased()) {
            let suffix = " \(number)"
            proposed = String(name.prefix(64 - suffix.count)) + suffix
            number += 1
        }
        return proposed
    }

    /// Updating is explicit and revision-checked. Import always creates a new
    /// local identity, even when a received file was exported by this machine.
    @discardableResult
    func save(_ draft: TitleTemplate, replacing original: Entry? = nil) async throws -> Entry {
        var value = draft
        value.pruneFiles()
        let base = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = original?.id ?? UUID()
        while true {
            try Task.checkCancellation()
            value.name = uniqueName(base, except: id)
            let (h, data) = try await Task.detached(priority: .userInitiated) { [value] in
                try Self.encode(value)
            }.value
            try Task.checkCancellation()
            guard h.name == uniqueName(base, except: id) else { continue }
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let url = file(id)
            if let original {
                try verifyCurrent(original, verifyBody: true)
                try data.write(to: url, options: .atomic)
            } else {
                // Publish only complete files. An interrupted write cannot
                // leave a readable header with missing media in the gallery.
                let staging = root.appendingPathComponent("." + UUID().uuidString + ".tmp")
                try data.write(to: staging, options: .withoutOverwriting)
                defer { try? fm.removeItem(at: staging) }
                try fm.moveItem(at: staging, to: url)
            }
            let entry = Entry(id: id, header: h)
            entries.removeAll { $0.id == id }
            entries.insert(entry, at: 0)
            return entry
        }
    }

    private func verifyCurrent(_ entry: Entry, verifyBody: Bool = false) throws {
        guard try self.entry(entry.id) == entry else { throw TitleIssue.changed }
        let url = file(entry.id)
        let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true else { throw TitleIssue.changed }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        let prefix = try stream.read(upToCount: 4096) ?? Data()
        guard try Self.header(prefix) == entry.header, let newline = prefix.firstIndex(of: 10) else { throw TitleIssue.changed }
        if verifyBody {
            try stream.seek(toOffset: UInt64(newline + 1))
            let limit = TitleTemplate.maximumBytes - newline - 1
            guard let body = try stream.read(upToCount: limit + 1), body.count <= limit,
                  EditorStickerLibrary.digest(body) == entry.digest else { throw TitleIssue.changed }
        }
    }

    func export(_ entry: Entry, to url: URL) async throws {
        guard url.isFileURL, !url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(
            root.standardizedFileURL.resolvingSymlinksInPath().path + "/") else { throw TitleIssue.changed }
        let template = try await load(entry)
        try await Task.detached(priority: .userInitiated) {
            let (_, bytes) = try Self.encode(template)
            try bytes.write(to: url, options: .atomic)
        }.value
    }

    func remove(_ entry: Entry) throws {
        try verifyCurrent(entry)
        try FileManager.default.trashItem(at: file(entry.id), resultingItemURL: nil)
        entries.removeAll { $0.id == entry.id }
    }
}
