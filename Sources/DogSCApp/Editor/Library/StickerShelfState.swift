import AppKit
import Observation
import UniformTypeIdentifiers

/// Search, disclosure and scroll requests belong to an editor window. Only
/// imported pictures and stars are shared between projects and launches.
@MainActor @Observable
final class StickerShelfState {
    var expanded: StickerCollection?
    var query = ""
    var favoritesOnly = false
    var error: String?
    private(set) var busy = false
    var reveal = 0
    @ObservationIgnored private let customLibrary: EditorStickerLibrary?
    var library: EditorStickerLibrary { customLibrary ?? .shared }
    var catalog: StickerCatalog { customLibrary?.catalog ?? .current }

    init(library: EditorStickerLibrary? = nil) {
        customLibrary = library
        if catalog.builtins.isEmpty { expanded = .mine }
    }

    var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var filtered: Bool { favoritesOnly || searching }
    var results: [StickerShelfItem] {
        let source = favoritesOnly ? library.favorites : catalog.builtins + library.imports
        return source.filter { $0.matches(query) }
    }

    func items(_ collection: StickerCollection) -> [StickerShelfItem] {
        collection == .mine ? library.imports : catalog.builtins.filter { $0.collection == collection }
    }

    func favorite(_ item: StickerShelfItem) {
        do { try library.toggleFavorite(item.id) }
        catch { self.error = appErrorDescription(error) }
    }

    func remove(_ item: StickerShelfItem) {
        do { try library.remove(item) }
        catch { self.error = appErrorDescription(error) }
    }

    func chooseImages() {
        guard !busy else { return }
        AppFilePanel.open(configure: { panel in
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowedContentTypes = [.image]
        }) { [weak self] urls in
            if let urls, !urls.isEmpty { self?.importFiles(urls) }
        }
    }

    func importFiles(_ urls: [URL]) {
        load(urls) { .file($0) }
    }

    func paste() {
        let board = NSPasteboard.general
        if let files = board.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            importFiles(files)
        } else if let data = board.data(forType: .png) ?? board.data(forType: .tiff) {
            load([data]) { .data($0, appLocalized("粘贴的图片")) }
        } else { error = appLocalized("剪贴板中没有可用的图片。") }
    }

    func accept(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, !busy else { return false }
        // Start every provider before returning to the drag session. Keep
        // the original drop order and decode only one bitmap at a time.
        let inputs = providers.map { provider in
            let isURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let type = isURL ? UTType.fileURL.identifier : (provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier)
            let name = provider.suggestedName ?? appLocalized("导入的图片")
            return AsyncStream<EditorStickerLibrary.Input> { buffer in
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    defer { buffer.finish() }
                    guard let data else { return }
                    if isURL {
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { return }
                        buffer.yield(.file(url))
                    } else {
                        buffer.yield(.data(data, name))
                    }
                }
            }
        }
        load(inputs) { stream in
            for await input in stream { return input }
            throw EditorStickerLibrary.ImportIssue.image
        }
        return true
    }

    private func load<T>(_ values: [T], input: @escaping @MainActor (T) async throws -> EditorStickerLibrary.Input) {
        guard !busy else { return }
        busy = true
        error = nil
        Task { @MainActor in
            defer { busy = false }
            var added = false
            for value in values {
                do {
                    let image = try await input(value)
                    try await library.importImage(image)
                    added = true
                } catch { self.error = appErrorDescription(error) }
            }
            if added {
                query = ""
                favoritesOnly = false
                expanded = .mine
                reveal += 1
            }
        }
    }
}
