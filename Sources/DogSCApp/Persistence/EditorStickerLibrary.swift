import AppKit
import CryptoKit
import ImageIO
import Observation
import UniformTypeIdentifiers

/// The global gallery owns only user imports. Built-ins are regenerated locally
/// and a placed sticker always belongs to the destination project.
@MainActor @Observable
final class EditorStickerLibrary {
    static let shared = EditorStickerLibrary(root: URL.applicationSupportDirectory
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "DogSC", isDirectory: true)
        .appendingPathComponent("Stickers", isDirectory: true))

    struct Entry: Codable, Equatable {
        let key: String
        let name: String

        var item: StickerShelfItem {
            .init(id: "mine-" + key, name: name, collection: .mine, source: .imported(key))
        }
    }
    private struct Index: Codable, Equatable {
        var imports: [Entry] = []
        var stars: [String] = []
    }

    enum Input: Sendable {
        case file(URL)
        case data(Data, String)
    }

    enum ImportIssue: LocalizedError {
        case image, animated, damaged
        var errorDescription: String? {
            switch self {
            case .image: appLocalized("无法读取图片，请选择 PNG、JPEG、HEIC 等静态图片。")
            case .animated: appLocalized("动态图片请从素材栏导入，贴图库只接受静态图片。")
            case .damaged: appLocalized("无法读取贴图库，已保留原文件。请检查贴图库目录。")
            }
        }
    }

    let root: URL
    let catalog: StickerCatalog
    private var index: Index
    private(set) var unavailable = false
    @ObservationIgnored private let thumbnails = NSCache<NSString, NSImage>()

    init(root: URL, catalog: StickerCatalog = .current) {
        self.root = root
        self.catalog = catalog
        let url = root.appendingPathComponent("library.json")
        var loaded = Index()
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                loaded = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
                var known = Set<String>()
                loaded.imports = loaded.imports.filter {
                    Self.validKey($0.key) && known.insert($0.key).inserted
                }
            } catch { unavailable = true }
        }
        self.index = loaded
        thumbnails.totalCostLimit = 24 * 1024 * 1024
    }

    var imports: [StickerShelfItem] { index.imports.map(\.item) }
    var favorites: [StickerShelfItem] { index.stars.compactMap { item($0) } }
    func isFavorite(_ id: String) -> Bool { index.stars.contains(id) }
    func item(_ id: String) -> StickerShelfItem? {
        catalog.byID[id] ?? index.imports.first { "mine-" + $0.key == id }?.item
    }

    private func save(_ next: Index) throws {
        guard !unavailable else { throw ImportIssue.damaged }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: root.appendingPathComponent("library.json"), options: .atomic)
        index = next
    }

    func toggleFavorite(_ id: String) throws {
        guard item(id) != nil else { throw StickerDrawing.Issue.invalid }
        var next = index
        if isFavorite(id) { next.stars.removeAll { $0 == id } }
        else { next.stars.insert(id, at: 0) }
        try save(next)
    }

    nonisolated private static func validKey(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func file(_ key: String) throws -> URL {
        guard Self.validKey(key) else { throw StickerDrawing.Issue.invalid }
        let directory = root.resolvingSymlinksInPath()
        let url = directory.appendingPathComponent(key + ".png")
        guard url.resolvingSymlinksInPath().path == url.path else { throw StickerDrawing.Issue.invalid }
        return url
    }

    func remove(_ item: StickerShelfItem) throws {
        guard case let .imported(key) = item.source, self.item(item.id) == item else { return }
        let url = try file(key)
        let previous = index
        var next = index
        next.imports.removeAll { $0.key == key }
        next.stars.removeAll { $0 == item.id }
        try save(next)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        } catch {
            try save(previous)
            throw error
        }
        thumbnails.removeObject(forKey: item.id as NSString)
    }

    /// Decode one input at a time off the UI thread. Even an interrupted batch
    /// publishes only complete entries. Reimporting the same pixels repairs
    /// missing files, preserving the item's favorites.
    @discardableResult
    func importImage(_ input: Input) async throws -> StickerShelfItem {
        guard !unavailable else { throw ImportIssue.damaged }
        let (entry, data) = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool { try Self.prepare(input) }
        }.value
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let url = try file(entry.key)
        let created = !fm.fileExists(atPath: url.path)
        if created || (try? Data(contentsOf: url, options: .mappedIfSafe)) != data {
            try data.write(to: url, options: .atomic)
        }
        if let existing = index.imports.first(where: { $0.key == entry.key }) { return existing.item }
        var next = index
        next.imports.insert(entry, at: 0)
        do { try save(next) }
        catch {
            if created { try? fm.removeItem(at: url) }
            throw error
        }
        return entry.item
    }

    nonisolated private static func prepare(_ input: Input) throws -> (Entry, Data) {
        let source: CGImageSource?
        let name: String
        switch input {
        case let .file(url):
            guard url.isFileURL else { throw ImportIssue.image }
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
            name = url.deletingPathExtension().lastPathComponent
        case let .data(data, label):
            source = CGImageSourceCreateWithData(data as CFData, nil)
            name = label
        }
        guard let source, let type = CGImageSourceGetType(source),
              UTType(type as String)?.conforms(to: .image) == true else { throw ImportIssue.image }
        guard CGImageSourceGetCount(source) == 1 else { throw ImportIssue.animated }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ImportIssue.image }
        let data = try png(image)
        return (Entry(key: digest(data), name: name), data)
    }

    nonisolated static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw StickerDrawing.Issue.drawing }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { throw StickerDrawing.Issue.drawing }
        return data as Data
    }

    func thumbnail(_ item: StickerShelfItem) -> NSImage? {
        let key: NSString
        if case let .symbol(symbol) = item.source, let label = symbol.design.text {
            key = (item.id + "-" + label) as NSString
        } else { key = item.id as NSString }
        if let cached = thumbnails.object(forKey: key) { return cached }
        let image: CGImage?
        switch item.source {
        case let .ink(kind, style):
            image = InkRenderer.thumbnail(kind.design(style), width: item.width, pixels: 224)
        case let .symbol(symbol):
            image = try? StickerDrawing.render(symbol.design, pixels: 168)
        case let .motif(id):
            return FolderArtwork.subject(id)
        case let .imported(key):
            guard let url = try? file(key), let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            image = FolderArtwork.thumbnail(source, pixels: 168)
        }
        guard let image else { return nil }
        let result = NSImage(cgImage: image, size: .zero)
        thumbnails.setObject(result, forKey: key, cost: image.width * image.height * 4)
        return result
    }
}
