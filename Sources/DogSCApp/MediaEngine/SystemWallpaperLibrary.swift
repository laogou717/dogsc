import AppKit
import AVFoundation
import Foundation
import RecorderCore
import SwiftUI

struct SystemWallpaperAsset: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case current
        case systemImage
        case screenSaverVideo
    }

    let id: String
    let url: URL
    let kind: Kind
    let familyName: String
    let variantName: String
    let version: WallpaperFileVersion

    var thumbnailKey: String { "\(url.path):\(version.key)" }

    var isVideo: Bool {
        kind == .screenSaverVideo
            || SystemWallpaperLibrary.isVideoURL(url)
    }
}

struct SystemWallpaperGroup: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let assets: [SystemWallpaperAsset]
    let isCurrentDesktop: Bool

    var preferredAsset: SystemWallpaperAsset? { assets.first }
}

private struct CurrentDesktopResolution: Sendable {
    let url: URL
    let familyName: String
    let variantName: String
}

private struct StoredDesktopSelection: Sendable {
    let providerID: String
    let appearance: String?
    let filePaths: [String]
    let identifiers: [String]
    let desktopPictureID: String?
}

fileprivate struct SystemWallpaperScanResult: Sendable {
    let assets: [SystemWallpaperAsset]
    let currentDesktopIssue: String?
    let watch: WallpaperWatch
    let hasAccessIssue: Bool
}

enum SystemWallpaperLibrary {
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    private static let imageExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "webp", "avif", "bmp", "gif",
    ]

    static func isImageURL(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    static func isVideoURL(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    /// A .madesktop file is a download descriptor. Its thumbnailPath is a
    /// Settings poster, never a substitute for the local image in a movie.
    static func resolvedMediaURL(
        forDesktopImageURL url: URL,
        locations: SystemWallpaperLocations = .init(),
        files: [SystemWallpaperFiles.File]? = nil
    ) -> URL? {
        guard url.isFileURL else { return nil }
        let isDescriptor = url.pathExtension.lowercased() == "madesktop"
        if !isDescriptor && !url.pathComponents.contains(".thumbnails") {
            guard isImageURL(url) || isVideoURL(url),
                  let version = WallpaperFileVersion(url), version.isRegular, version.size > 0,
                  FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return url.standardizedFileURL.resolvingSymlinksInPath()
        }
        var id = url.deletingPathExtension().lastPathComponent
        if isDescriptor, let data = try? Data(contentsOf: url),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let name = info["mobileAssetID"] as? String, !name.isEmpty {
            id = name
        }
        return downloadedPicture(id: id, locations: locations, files: files)
    }

    private static func downloadedPicture(
        id: String, locations: SystemWallpaperLocations, files: [SystemWallpaperFiles.File]?
    ) -> URL? {
        // The synchronous new-recording path only needs the download stores.
        var downloads = SystemWallpaperFiles()
        if files == nil { downloads.collect(locations.downloads, from: .downloads) }
        return (files ?? downloads.files).first {
            $0.source == .downloads && $0.name.caseInsensitiveCompare(id) == .orderedSame
                && ($0.isVideo || files != nil || SystemWallpaperFiles.isImage($0.url, provider: false))
        }?.url
    }

    @MainActor
    fileprivate static var desktopURL: URL? {
        (NSScreen.main ?? NSScreen.screens.first).flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
    }

    @MainActor
    static func currentBackgroundSource() -> BackgroundSource? {
        guard let mediaURL = resolveCurrentDesktop(workspaceURL: desktopURL, locations: .init())?.url else { return nil }
        if isVideoURL(mediaURL) {
            return .systemVideo(absolutePath: mediaURL.path)
        }
        return .systemImage(absolutePath: mediaURL.path)
    }

    private static func resolveCurrentDesktop(
        workspaceURL: URL?, locations: SystemWallpaperLocations, files: [SystemWallpaperFiles.File]? = nil
    ) -> CurrentDesktopResolution? {
        let storedSelection = storedDesktopSelection(at: locations.index)
        // An explicit file on the requested display is more specific than
        // the global Store default. Ignore the OS placeholder for providers.
        let placeholder = workspaceURL?.lastPathComponent == "DefaultDesktop.heic"
            && workspaceURL?.deletingLastPathComponent().lastPathComponent == "CoreServices"
        if let url = workspaceURL, !placeholder || storedSelection == nil,
           let resolved = resolvedMediaURL(forDesktopImageURL: url, locations: locations, files: files) {
            let title = wallpaperDescriptor(for: resolved.deletingPathExtension().lastPathComponent,
                                            isVideo: isVideoURL(resolved))
            return CurrentDesktopResolution(url: resolved, familyName: title.family, variantName: title.variant)
        }
        if let storedSelection,
           let storedURL = mediaURL(for: storedSelection, locations: locations, files: files) {
            let descriptor = wallpaperDescriptor(
                for: storedURL.deletingPathExtension().lastPathComponent,
                isVideo: isVideoURL(storedURL)
            )
            let providerName = providerDisplayName(
                providerID: storedSelection.providerID, root: locations.extensions,
                fallback: descriptor.family
            )
            let variant = localizedAppearance(storedSelection.appearance)
                ?? descriptor.variant
            return CurrentDesktopResolution(
                url: storedURL,
                familyName: providerName,
                variantName: variant
            )
        }

        return nil
    }

    /// Only the public screen query needs AppKit's main thread. Directory
    /// traversal, plist reads and metadata inspection stay on the worker.
    fileprivate static func scan(
        locations: SystemWallpaperLocations, workspaceURL: URL?, previous: [SystemWallpaperAsset]
    ) async -> SystemWallpaperScanResult {
        return await Task.detached(priority: .utility) {
            await scanOnWorker(locations: locations, workspaceURL: workspaceURL, previous: previous)
        }.value
    }

    private static func aerialLabels(_ urls: [URL]) -> [String: String] {
        var names: [String: String] = [:]
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let assets = root["assets"] as? [[String: Any]] else { continue }
            for asset in assets {
                guard let id = (asset["id"] as? String)?.lowercased(),
                      let label = (asset["accessibilityLabel"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty, names[id] == nil else { continue }
                names[id] = label
            }
        }
        return names
    }

    /// Probe tracks, not frames. Reuse known-good metadata on refresh, and
    /// bound concurrency even for a fully downloaded Aerial collection.
    private static func validFiles(
        _ source: [SystemWallpaperFiles.File], previous: [SystemWallpaperAsset]
    ) async -> [SystemWallpaperFiles.File] {
        let known = Set(previous.lazy.filter { $0.kind != .current }.map(\.version))
        return await withTaskGroup(of: SystemWallpaperFiles.File?.self) { group in
            var result: [SystemWallpaperFiles.File] = []
            var pending = 0
            for file in source {
                if known.contains(file.version) {
                    result.append(file)
                    continue
                }
                if pending == 4 {
                    if let next = await group.next(), let next { result.append(next) }
                    pending -= 1
                }
                pending += 1
                group.addTask {
                    if file.isVideo {
                        let movie = AVURLAsset(url: file.url)
                        guard let tracks = try? await movie.loadTracks(withMediaType: .video),
                              !tracks.isEmpty else { return nil }
                    } else if !SystemWallpaperFiles.isImage(file.url, provider: file.provider != nil) {
                        return nil
                    }
                    return file
                }
            }
            for await file in group {
                if let file { result.append(file) }
            }
            return result.sorted { $0.url.path < $1.url.path }
        }
    }

    fileprivate static func scanOnWorker(
        locations: SystemWallpaperLocations, workspaceURL: URL?, previous: [SystemWallpaperAsset] = []
    ) async -> SystemWallpaperScanResult {
        var inventory = SystemWallpaperFiles()
        inventory.watch.record(locations.index)
        inventory.watch.record(locations.extensions)
        let manifests = locations.manifests
        for manifest in manifests { inventory.watch.record(manifest) }
        inventory.collect(locations.downloads, from: .downloads)
        inventory.collect(locations.pictures, from: .pictures)
        inventory.collect(locations.movies, from: .movies)
        inventory.collect(wallpaperProviderResourceRoots(at: locations.extensions), from: .provider)
        let files = await validFiles(inventory.files, previous: previous)
        let current = resolveCurrentDesktop(workspaceURL: workspaceURL, locations: locations, files: files)
        var results: [SystemWallpaperAsset] = []
        if let current, let version = inventory.watch.record(current.url) {
            results.append(SystemWallpaperAsset(
                id: "current:\(current.url.path)", url: current.url, kind: .current,
                familyName: "当前桌面", variantName: "\(current.familyName) · \(current.variantName)", version: version
            ))
        }
        let names = files.contains { $0.isVideo && UUID(uuidString: $0.name) != nil } ? aerialLabels(manifests) : [:]
        for file in files {
            let kind: SystemWallpaperAsset.Kind = file.isVideo ? .screenSaverVideo : .systemImage
            let label: String
            if file.name == "DefaultAerial", file.url.deletingLastPathComponent().lastPathComponent == ".default" {
                label = "默认航拍"
            } else if file.isVideo, UUID(uuidString: file.name) != nil {
                label = names[file.name.lowercased()] ?? "本机屏保 · \(file.name.prefix(8))"
            } else {
                label = file.name
            }
            let solid = file.url.deletingLastPathComponent().lastPathComponent == "Solid Colors"
            let title = wallpaperDescriptor(for: label, isVideo: file.isVideo)
            results.append(SystemWallpaperAsset(
                id: "\(kind.rawValue):\(file.url.path)", url: file.url, kind: kind,
                familyName: solid ? "纯色" : title.family, variantName: solid ? label : title.variant,
                version: file.version
            ))
        }
        return SystemWallpaperScanResult(
            assets: results,
            currentDesktopIssue: current == nil ? "未找到当前桌面可用的本地原图或视频。" : nil,
            watch: inventory.watch, hasAccessIssue: inventory.hasAccessIssue
        )
    }

    private static func storedDesktopSelection(at indexURL: URL) -> StoredDesktopSelection? {
        guard let data = try? Data(contentsOf: indexURL),
              let root = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any] else { return nil }

        var content: [String: Any]?
        for key in ["AllSpacesAndDisplays", "SystemDefault"] {
            guard let container = root[key] as? [String: Any] else { continue }
            for mode in ["Linked", "Desktop"] {
                guard let provider = container[mode] as? [String: Any],
                      let value = provider["Content"] as? [String: Any],
                      let choices = value["Choices"] as? [[String: Any]], !choices.isEmpty else { continue }
                content = value
                break
            }
            if content != nil { break }
        }
        guard let content,
              let choices = content["Choices"] as? [[String: Any]],
              let choice = choices.first,
              let providerID = choice["Provider"] as? String else { return nil }

        var strings: [String] = []
        collectStrings(from: choice["Files"], into: &strings)
        var config = choice["Configuration"]
        if let data = config as? Data {
            config = try? PropertyListSerialization.propertyList(from: data, format: nil)
        }
        collectStrings(from: config, into: &strings)
        let options = config as? [String: Any]
        var appearance: String?
        if let encoded = content["EncodedOptionValues"] as? Data,
           let decoded = try? PropertyListSerialization.propertyList(
               from: encoded,
               options: [],
               format: nil
           ) {
            collectStrings(from: decoded, into: &strings)
            appearance = nestedString(
                decoded,
                keys: ["values", "appearance", "picker", "_0", "id"]
            )
        }
        let filePaths = strings.compactMap { value -> String? in
            if value.hasPrefix("file://"), let url = URL(string: value) {
                return url.path
            }
            return value.hasPrefix("/") ? value : nil
        }
        return StoredDesktopSelection(
            providerID: providerID,
            appearance: appearance,
            filePaths: Array(Set(filePaths)).sorted(),
            identifiers: strings.filter { UUID(uuidString: $0) != nil },
            desktopPictureID: options?["mobileAssetID"] as? String ?? options?["DesktopPictureID"] as? String
        )
    }

    private static func mediaURL(
        for selection: StoredDesktopSelection,
        locations: SystemWallpaperLocations,
        files: [SystemWallpaperFiles.File]?
    ) -> URL? {
        for path in selection.filePaths {
            if let resolved = resolvedMediaURL(forDesktopImageURL: URL(fileURLWithPath: path),
                                               locations: locations, files: files) {
                return resolved
            }
        }
        if let id = selection.desktopPictureID,
           let url = downloadedPicture(id: id, locations: locations, files: files) { return url }
        if !selection.identifiers.isEmpty {
            var movies = SystemWallpaperFiles()
            if files == nil { movies.collect(locations.movies, from: .movies) }
            for id in selection.identifiers {
                if let match = (files ?? movies.files).first(where: {
                    $0.isVideo && $0.name.caseInsensitiveCompare(id) == .orderedSame
                }) { return match.url }
            }
        }
        guard let bundleURL = wallpaperProviderBundleURL(providerID: selection.providerID, root: locations.extensions)
        else { return nil }
        let resources = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        var provider = SystemWallpaperFiles()
        if files == nil { provider.collect([resources], from: .provider) }
        let candidates = (files ?? provider.files).filter { $0.provider?.path == resources.path }
        let videos = candidates.filter(\.isVideo).map(\.url)
        if let video = preferredResource(videos, appearance: selection.appearance) { return video }
        let images = candidates.filter {
            !$0.isVideo && (files != nil || SystemWallpaperFiles.isImage($0.url, provider: true))
        }
        return preferredResource(images.map(\.url), appearance: selection.appearance)
    }

    private static func wallpaperProviderBundleURL(
        providerID: String, root: URL
    ) -> URL? {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return children.first { Bundle(url: $0)?.bundleIdentifier == providerID }
    }

    private static func wallpaperProviderResourceRoots(at root: URL) -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return children.compactMap { bundleURL in
            let bundleID = Bundle(url: bundleURL)?.bundleIdentifier?.lowercased() ?? ""
            let name = bundleURL.lastPathComponent.lowercased()
            guard bundleID.contains("wallpaper") || name.contains("wallpaper") else {
                return nil
            }
            return bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        }
    }

    private nonisolated static func preferredResource(
        _ resources: [URL],
        appearance: String?
    ) -> URL? {
        guard !resources.isEmpty else { return nil }
        let normalizedAppearance = appearance?.lowercased()
        if let normalizedAppearance,
           let exact = resources.first(where: {
               $0.deletingPathExtension().lastPathComponent.lowercased()
                   .contains(normalizedAppearance)
           }) {
            return exact
        }
        return resources.sorted { $0.path < $1.path }.first
    }

    private nonisolated static func providerDisplayName(
        providerID: String, root: URL,
        fallback: String
    ) -> String {
        guard let bundleURL = wallpaperProviderBundleURL(providerID: providerID, root: root) else {
            return fallback
        }
        let manifestURL = bundleURL.appendingPathComponent(
            "Contents/Resources/manifest.json"
        )
        if let data = try? Data(contentsOf: manifestURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let identifier = root["identifier"] as? String,
           !identifier.isEmpty {
            return identifier
        }
        let displayName = Bundle(url: bundleURL)?
            .object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        return displayName?
            .replacingOccurrences(of: "Wallpaper", with: "")
            .replacingOccurrences(of: "Extension", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? fallback
    }

    private nonisolated static func nestedString(
        _ value: Any,
        keys: [String]
    ) -> String? {
        var current: Any = value
        for key in keys {
            guard let dictionary = current as? [String: Any],
                  let next = dictionary[key] else { return nil }
            current = next
        }
        return current as? String
    }

    private nonisolated static func collectStrings(
        from value: Any?,
        into result: inout [String]
    ) {
        guard let value else { return }
        if let string = value as? String {
            result.append(string)
        } else if let data = value as? Data,
                  let decoded = try? PropertyListSerialization.propertyList(
                      from: data,
                      options: [],
                      format: nil
                  ) {
            collectStrings(from: decoded, into: &result)
        } else if let array = value as? [Any] {
            array.forEach { collectStrings(from: $0, into: &result) }
        } else if let dictionary = value as? [String: Any] {
            dictionary.values.forEach { collectStrings(from: $0, into: &result) }
        }
    }

    private nonisolated static func localizedAppearance(_ value: String?) -> String? {
        switch value?.lowercased() {
        case "dark": return "深色"
        case "light": return "浅色"
        case "dynamic": return "动态"
        case "automatic", "auto": return "自动"
        default: return nil
        }
    }

    private nonisolated static func wallpaperDescriptor(
        for rawName: String,
        isVideo: Bool
    ) -> (family: String, variant: String) {
        let spaced = rawName
            .replacingOccurrences(
                of: "([a-z])([A-Z])",
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .replacingOccurrences(of: "i Mac", with: "iMac")
            .replacingOccurrences(of: "Mac Book", with: "MacBook")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes: [(String, String)] = [
            ("Light Landscape", "浅色 · 横向"), ("Dark Landscape", "深色 · 横向"),
            ("Light Portrait", "浅色 · 纵向"), ("Dark Portrait", "深色 · 纵向"),
            ("Sky Blue", "天蓝"), ("Space Gray Pro", "深空灰 Pro"),
            ("Electric Blue", "电光蓝"), ("Rose Gold", "玫瑰金"),
            ("Light", "浅色"), ("Dark", "深色"), ("Silver", "银色"),
            ("Purple", "紫色"), ("Yellow", "黄色"), ("Orange", "橙色"),
            ("Magenta", "洋红"), ("Green", "绿色"), ("Blue", "蓝色"),
            ("Pink", "粉色"), ("Red", "红色"), ("Grey", "灰色"),
            ("Gray", "灰色"), ("Black", "黑色"), ("White", "白色"),
        ]
        for (suffix, localized) in suffixes where spaced.hasSuffix(" \(suffix)") {
            let family = String(spaced.dropLast(suffix.count + 1))
            return (family, localized)
        }
        return (spaced, isVideo ? "动态" : "默认")
    }

    nonisolated static func variantSortRank(_ variant: String) -> Int {
        let normalized = variant.lowercased()
        let order = [
            "自动", "动态", "蓝色", "天蓝", "浅色", "深色", "银色", "深空灰",
            "绿色", "黄色", "橙色", "粉色", "紫色", "红色", "黑色", "白色",
            "默认",
        ]
        return order.firstIndex(where: { normalized.contains($0) }) ?? order.count
    }
}

@MainActor
final class SystemWallpaperCatalog: ObservableObject {
    static let shared = SystemWallpaperCatalog()

    @Published private(set) var assets: [SystemWallpaperAsset] = []
    @Published private(set) var imageGroups: [SystemWallpaperGroup] = []
    @Published private(set) var videoGroups: [SystemWallpaperGroup] = []
    @Published private(set) var isLoading = false
    @Published private(set) var currentDesktopIssue: String?
    private var assetsByCanonicalPath: [String: SystemWallpaperAsset] = [:]
    private var canonicalPathCache: [String: String] = [:]
    @Published private(set) var hasAccessIssue = false
    private let locations: SystemWallpaperLocations
    private let currentDesktopURL: @MainActor () -> URL?
    private var lastDesktopURL: URL?
    private var watch: WallpaperWatch?
    private var inFlight: Task<Void, Never>?

    init(locations: SystemWallpaperLocations = .init(),
         currentDesktopURL: @escaping @MainActor () -> URL? = { SystemWallpaperLibrary.desktopURL }) {
        self.locations = locations
        self.currentDesktopURL = currentDesktopURL
    }

    /// O(1) wallpaper lookup by path without scanning the catalog or issuing
    /// per-asset `realpath` syscalls during inspector slider redraws.
    func asset(forPath path: String) -> SystemWallpaperAsset? {
        if let direct = assetsByCanonicalPath[path] {
            return direct
        }
        let canonical: String
        if let cached = canonicalPathCache[path] {
            canonical = cached
        } else {
            canonical = URL(fileURLWithPath: path)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            canonicalPathCache[path] = canonical
        }
        return assetsByCanonicalPath[canonical]
    }

    var currentDesktopGroup: SystemWallpaperGroup? {
        let current = assets.filter { $0.kind == .current }
        guard !current.isEmpty else { return nil }
        return SystemWallpaperGroup(
            id: "current-desktop",
            name: appLocalized("当前桌面"),
            assets: current,
            isCurrentDesktop: true
        )
    }

    func loadIfNeeded() async {
        if let watch, lastDesktopURL == currentDesktopURL() {
            let changed = await Task.detached(priority: .utility) { watch.hasChanges }.value
            guard changed else { return }
        }
        await refresh()
    }

    func refresh() async {
        // The catalog owns the work. A tab transition can cancel the first
        // subscriber while the replacement is already awaiting this scan.
        if let inFlight {
            await inFlight.value
            return
        }
        let task = Task { await self.updateCatalog() }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func updateCatalog() async {
        isLoading = true
        defer { isLoading = false }
        let desktop = currentDesktopURL()
        let result = await SystemWallpaperLibrary.scan(locations: locations, workspaceURL: desktop, previous: assets)
        lastDesktopURL = desktop
        if assets != result.assets {
            let (images, videos) = await Task.detached(priority: .utility) {
                (
                    Self.groupedAssets(result.assets.filter { $0.kind == .systemImage }),
                    Self.groupedAssets(result.assets.filter { $0.kind == .screenSaverVideo })
                )
            }.value
            var byPath: [String: SystemWallpaperAsset] = [:]
            for asset in result.assets where byPath[asset.url.path] == nil {
                byPath[asset.url.path] = asset
            }
            canonicalPathCache.removeAll(keepingCapacity: true)
            assetsByCanonicalPath = byPath
            imageGroups = images
            videoGroups = videos
            assets = result.assets
        }
        if currentDesktopIssue != result.currentDesktopIssue { currentDesktopIssue = result.currentDesktopIssue }
        if hasAccessIssue != result.hasAccessIssue { hasAccessIssue = result.hasAccessIssue }
        watch = result.watch
    }

    func monitorChanges() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await loadIfNeeded()
        }
    }

    private nonisolated static func groupedAssets(
        _ source: [SystemWallpaperAsset]
    ) -> [SystemWallpaperGroup] {
        Dictionary(grouping: source) { $0.familyName.localizedLowercase }
            .map { key, assets in
                // Physical aliases were removed during discovery. A translated
                // display name is not an identity: two Aerials can share it.
                let variants = Dictionary(grouping: assets, by: \.variantName)
                var nextNumber: [String: Int] = [:]
                let distinct = assets.map { asset in
                    guard let same = variants[asset.variantName], same.count > 1 else { return asset }
                    nextNumber[asset.variantName, default: 0] += 1
                    let suffix = same.count == 2 && same[0].url.pathExtension.lowercased() != same[1].url.pathExtension.lowercased()
                        ? asset.url.pathExtension.uppercased() : String(nextNumber[asset.variantName, default: 1])
                    return SystemWallpaperAsset(id: asset.id, url: asset.url, kind: asset.kind,
                        familyName: asset.familyName, variantName: "\(asset.variantName) · \(suffix)",
                        version: asset.version)
                }
                let sorted = distinct.sorted {
                    let leftRank = SystemWallpaperLibrary.variantSortRank($0.variantName)
                    let rightRank = SystemWallpaperLibrary.variantSortRank($1.variantName)
                    if leftRank != rightRank { return leftRank < rightRank }
                    if $0.variantName != $1.variantName {
                        return $0.variantName.localizedStandardCompare($1.variantName) == .orderedAscending
                    }
                    return $0.url.path < $1.url.path
                }
                return SystemWallpaperGroup(
                    id: "\(assets[0].kind.rawValue):\(key)",
                    name: sorted.first?.familyName ?? key,
                    assets: sorted,
                    isCurrentDesktop: false
                )
            }
            .sorted {
                if ($0.name == "纯色") != ($1.name == "纯色") { return $1.name == "纯色" }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private actor SystemWallpaperThumbnailDecodeGate {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        permits = max(limit, 1)
    }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            permits += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

@MainActor
enum SystemWallpaperThumbnailLoader {
    /// System HEIC files and Aerial videos can be 4K/6K. The picker only draws
    /// a roughly 92×54 point card, so keep one shared, bounded thumbnail cache
    /// and never decode a full still merely to populate the grid.
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 42
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()

    private static let gridAspectRatio: CGFloat = 92.0 / 54.0
    /// A wallpaper page can expose many local 4K movies at once. Allowing every
    /// visible tile to launch an AVAssetImageGenerator concurrently can starve
    /// the selected movie's first hardware decode. Two background generators
    /// keep scrolling responsive without competing with live playback.
    private static let videoDecodeGate = SystemWallpaperThumbnailDecodeGate(
        limit: 2
    )

    private static func cacheKey(for url: URL) -> NSString {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        return "\(canonical.path):\(WallpaperFileVersion(canonical)?.key ?? "")" as NSString
    }

    static func cachedImage(at url: URL) -> NSImage? {
        cache.object(forKey: cacheKey(for: url))
    }

    /// `SystemWallpaperAsset.url` is already standardized and symlink-resolved
    /// during the background scan, so tile lookup avoids `realpath` syscalls.
    static func cachedImage(for asset: SystemWallpaperAsset) -> NSImage? {
        cache.object(forKey: asset.thumbnailKey as NSString)
    }

    // The quick strip and the grid can request the same still before the
    // first decode has populated the cache. Share only that small thumbnail.
    private static var pendingStills: [String: Task<NSImage?, Never>] = [:]

    static func image(for asset: SystemWallpaperAsset) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = cachedImage(for: asset) { return cached }
        let path = asset.thumbnailKey
        if asset.isVideo {
            return await image(at: asset.url, isVideo: true, precomputedKey: path as NSString)
        }
        if let pending = pendingStills[path] { return await pending.value }
        let task = Task {
            await image(at: asset.url, isVideo: false, precomputedKey: path as NSString)
        }
        pendingStills[path] = task
        defer { pendingStills[path] = nil }
        return await task.value
    }

    /// The selected tile and canvas preview share one path-keyed cache. A
    /// visible tile can therefore become an immediate poster for a 6K HEIC or
    /// 4K screensaver instead of making the canvas repeat the same decode.
    static func image(at url: URL, isVideo: Bool, precomputedKey: NSString? = nil) async -> NSImage? {
        let key = precomputedKey ?? cacheKey(for: url)
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let decoded: NSImage?
        if !isVideo {
            decoded = await WallpaperThumbnailLoader.image(
                at: url,
                maximumPixelSize: 360,
                aspectRatio: gridAspectRatio
            )
        } else {
            await videoDecodeGate.acquire()
            if Task.isCancelled {
                await videoDecodeGate.release()
                return nil
            }
            let avAsset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: avAsset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 360, height: 220)
            do {
                let result = try await generator.image(at: .zero)
                decoded = Task.isCancelled
                    ? nil
                    : NSImage(cgImage: result.image, size: .zero)
            } catch {
                decoded = nil
            }
            await videoDecodeGate.release()
        }

        guard let decoded, !Task.isCancelled else { return nil }
        cache.setObject(
            decoded,
            forKey: key,
            cost: WallpaperThumbnailDecoder.decodedByteCost(of: decoded)
        )
        return decoded
    }
}

struct SystemWallpaperThumbnail: View {
    let asset: SystemWallpaperAsset
    @State private var image: NSImage?

    init(asset: SystemWallpaperAsset) {
        self.asset = asset
        _image = State(initialValue: SystemWallpaperThumbnailLoader.cachedImage(for: asset))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(white: 0.10)
                    EditorSymbol(asset.isVideo ? "film.fill" : "photo.fill")
                        .foregroundStyle(EditorTheme.secondaryText)
                }
            }
        }
        .clipped()
        .task(id: asset.thumbnailKey) {
            if let cached = SystemWallpaperThumbnailLoader.cachedImage(for: asset) {
                if image !== cached {
                    image = cached
                }
                return
            }
            image = nil
            let thumbnail = await SystemWallpaperThumbnailLoader.image(for: asset)
            guard !Task.isCancelled else { return }
            image = thumbnail
        }
    }
}
