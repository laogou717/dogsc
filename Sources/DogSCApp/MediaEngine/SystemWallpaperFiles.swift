import Foundation
import ImageIO

/// Keep discovery, desktop descriptor lookup and change detection on the same
/// set of wallpaper-specific directories. Never enumerate a user's photo library.
struct SystemWallpaperLocations: Sendable {
    var userLibrary = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
    var localLibrary = URL(fileURLWithPath: "/Library", isDirectory: true)
    var systemLibrary = URL(fileURLWithPath: "/System/Library", isDirectory: true)

    var index: URL { userLibrary.appendingPathComponent("Application Support/com.apple.wallpaper/Store/Index.plist") }
    var extensions: URL { systemLibrary.appendingPathComponent("ExtensionKit/Extensions") }
    var downloads: [URL] {
        [userLibrary, localLibrary].map { $0.appendingPathComponent("Application Support/com.apple.mobileAssetDesktop") }
        + ["AssetsV2", "Assets"].map { systemLibrary.appendingPathComponent("\($0)/com_apple_MobileAsset_DesktopPicture") }
    }
    var aerials: [URL] {
        [userLibrary, localLibrary].map { $0.appendingPathComponent("Application Support/com.apple.wallpaper/aerials") }
    }
    var legacyAerials: [URL] {
        [userLibrary, localLibrary].map { $0.appendingPathComponent("Application Support/com.apple.idleassetsd/Customer") }
    }
    var manifests: [URL] {
        aerials.map { $0.appendingPathComponent("manifest/entries.json") }
        + legacyAerials.map { $0.appendingPathComponent("entries.json") }
        + [extensions.appendingPathComponent("WallpaperAerialsExtension.appex/Contents/Resources/entries.json")]
    }
    var movies: [URL] {
        aerials.map { $0.appendingPathComponent("videos") } + legacyAerials
        + [systemLibrary, localLibrary, userLibrary].map { $0.appendingPathComponent("Screen Savers") }
    }
    var pictures: [URL] {
        [systemLibrary, localLibrary, userLibrary].map { $0.appendingPathComponent("Desktop Pictures") }
        + [systemLibrary.appendingPathComponent("Wallpapers")]
    }
}

/// Directory mtimes alone miss both nested updates and writes to an existing
/// download. stat also notices a same-path, same-size atomic replacement.
struct WallpaperFileVersion: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int
    let isDirectory: Bool
    let isRegular: Bool

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        // Cloud-only placeholders have a logical size but no local bytes.
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        isDirectory = info.st_mode & S_IFMT == S_IFDIR
        isRegular = info.st_mode & S_IFMT == S_IFREG
    }

    var identity: String { "\(device):\(inode)" }
    var key: String { "\(identity):\(size):\(seconds):\(nanos)" }
}

struct WallpaperWatch: Sendable {
    private var states: [URL: WallpaperFileVersion?] = [:]

    @discardableResult
    mutating func record(_ url: URL) -> WallpaperFileVersion? {
        let version = WallpaperFileVersion(url)
        // Preserve a missing directory too. Its first download creates it.
        states.updateValue(version, forKey: url)
        return version
    }

    var hasChanges: Bool {
        states.contains { WallpaperFileVersion($0.key) != $0.value }
    }
}

struct SystemWallpaperFiles {
    enum Source: Sendable { case pictures, downloads, movies, provider }

    struct File: Sendable {
        let url: URL
        let version: WallpaperFileVersion
        let name: String
        let source: Source
        let provider: URL?
        let isVideo: Bool
    }

    var watch = WallpaperWatch()
    private(set) var files: [File] = []
    private(set) var hasAccessIssue = false
    private var seen: Set<String> = []
    private var mobileNames: [URL: String] = [:]

    mutating func collect(_ roots: [URL], from source: Source) {
        let manager = FileManager.default
        for root in roots {
            let folder = watch.record(root)
            if folder == nil {
                // Optional directories are normally absent until the first download.
                if access(root.path, R_OK) != 0 && (errno == EACCES || errno == EPERM) { hasAccessIssue = true }
                continue
            }
            guard folder?.isDirectory == true else { continue }
            var denied = false
            let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                options: source == .downloads ? [] : [.skipsPackageDescendants]) { _, error in
                let error = error as NSError
                if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError { denied = true }
                return true
            }
            guard let enumerator else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent.lowercased()
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                if (name.hasPrefix(".") && name != ".wallpapers" && name != ".default")
                    || name == "thumbnails" || name.hasSuffix(".download") || name.hasSuffix(".partial") {
                    if isDirectory { enumerator.skipDescendants() }
                    continue
                }
                if isDirectory {
                    if name.hasSuffix(".lproj") || name.hasSuffix(".bundle") {
                        enumerator.skipDescendants()
                    } else if source != .provider {
                        watch.record(url)
                    }
                    continue
                }
                if source == .downloads && name == "info.plist" { watch.record(url) }
                let video = SystemWallpaperLibrary.isVideoURL(url)
                guard video || (source != .movies && SystemWallpaperLibrary.isImageURL(url)),
                      !name.contains("thumbnail") else { continue }
                // Provider resources live on the sealed system volume. Recheck
                // the bundle roots, not hundreds of immutable picker images.
                let stamp = source == .provider ? WallpaperFileVersion(url) : watch.record(url)
                guard let version = stamp, version.isRegular, version.size > 0 else { continue }
                guard manager.isReadableFile(atPath: url.path) else { denied = true; continue }
                guard seen.insert(version.identity).inserted else { continue }
                let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
                let label = source == .downloads ? mobileAssetName(for: url, root: root) : nil
                files.append(File(url: canonical, version: version,
                    name: label ?? url.deletingPathExtension().lastPathComponent,
                    source: source, provider: source == .provider ? root : nil, isVideo: video))
            }
            hasAccessIssue = hasAccessIssue || denied
        }
    }

    /// Older MobileAsset stores sometimes use a generic payload filename
    /// inside a hash-named .asset directory. The sibling plist carries its ID.
    private mutating func mobileAssetName(for url: URL, root: URL) -> String? {
        var directory = url.deletingLastPathComponent()
        while directory.path.count > root.path.count {
            if directory.pathExtension == "asset" {
                if let name = mobileNames[directory] { return name }
                let plist = directory.appendingPathComponent("Info.plist")
                watch.record(plist)
                guard let data = try? Data(contentsOf: plist),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let id = (info["MobileAssetProperties"] as? [String: Any])?["DesktopPictureID"] as? String
                        ?? info["DesktopPictureID"] as? String, !id.isEmpty else { return nil }
                mobileNames[directory] = id
                return id
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    /// Extension bundles also ship picker posters, icons and textures. File size
    /// is a poor proxy for resolution: a 214px poster can exceed a flat 6K HEIC.
    static func isImage(_ url: URL, provider: Bool) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = values[kCGImagePropertyPixelWidth] as? Int,
              let h = values[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return false }
        return !provider || max(w, h) >= 720
    }
}
