import Foundation
import ImageIO
import RecorderCore
import UniformTypeIdentifiers

/// Publish only the chosen scene and its stereo effect. The page is a complete,
/// seekable DogSC motion, including any still it needs. Project files never
/// point at an installed bundle or at the shelf's demo movies.
struct TitleSceneAssets: Sendable {
    let pagePath: String
    let soundPath: String
    let page: Data
    let sound: Data

    static func isPortraitPage(_ name: String) -> Bool {
        name.hasSuffix(".html") && (name.hasPrefix("title-clowned-") || name.hasPrefix("title-puzzled-"))
    }

    /// Older projects embed the original two portrait functions. Replace only
    /// that exact bundled drawing in memory, preserving text, timing, custom
    /// pages and the content-addressed files used by undo and cross-project paste.
    static func correctedPortraitPage(_ html: String, at url: URL) -> String? {
        guard isPortraitPage(url.lastPathComponent),
              let start = html.range(of: "// Sticker portraits are drawn to the lower edge")?.lowerBound,
              let end = html.range(of: "function notSure(", range: start..<html.endIndex)?.lowerBound,
              EditorStickerLibrary.digest(Data(html[start..<end].utf8))
                == "30402049842c3471d0410591307389575f09e26b74da3d46154c46006b04b89c",
              let portraitDrawing else { return nil }
        return html.replacingCharacters(in: start..<end, with: portraitDrawing)
    }

    private static let portraitDrawing: String? = {
        let url = TitleScene.resources.appendingPathComponent("Drawing/Reactions.js")
        guard let script = try? String(contentsOf: url, encoding: .utf8),
              let end = script.range(of: "function notSure(")?.lowerBound else { return nil }
        return String(script[..<end])
    }()

    init(scene: TitleScene, still: CGImage? = nil, overlay: Bool) throws {
        page = try TitleDesign(scene: scene).page(duration: scene.definition.duration, overlay: overlay,
            still: Self.jpeg(still), files: [:])
        sound = try Data(contentsOf: scene.soundURL)
        let base = "assets/title-\(scene.rawValue)-"
        pagePath = base + EditorStickerLibrary.digest(page) + ".html"
        soundPath = base + EditorStickerLibrary.digest(sound) + ".m4a"
    }

    static func jpeg(_ image: CGImage?) -> String? {
        let data = NSMutableData()
        guard let image, let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.91] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }

    /// Copy the authored page (including its original freeze frame) when a
    /// title is pasted into a different project. Pasteboard paths are untrusted.
    init(copying clip: AnimationClip, from source: URL) throws {
        guard source.isFileURL, clip.isDesignedTitle, let role = clip.titleSceneID else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let base = "assets/title-\(role)-"
        let session = RecordingSession(packageURL: source)
        func read(_ path: String, suffix: String) throws -> Data {
            guard path.hasPrefix(base), path.hasSuffix(suffix),
                  path.utf8.count == base.utf8.count + 64 + suffix.utf8.count,
                  path == "assets/" + (path as NSString).lastPathComponent,
                  let file = ProjectStore.resolve(relativePath: path, session: session),
                  file.path == source.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(path).path
            else { throw CocoaError(.fileReadInvalidFileName) }
            let facts = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard facts.isRegularFile == true, let count = facts.fileSize, count <= (suffix == ".html" ? TitleTemplate.maximumBytes : TitleTemplate.maximumAssetBytes) else {
                throw CocoaError(.fileReadTooLarge)
            }
            let data = try Data(contentsOf: file)
            guard path == base + EditorStickerLibrary.digest(data) + suffix else { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
        pagePath = clip.sourcePath
        page = try read(clip.sourcePath, suffix: ".html")
        if let effect = clip.soundtrack?.path {
            let ext = (effect as NSString).pathExtension
            guard TitleTemplate.audioTypes.contains(ext) else { throw CocoaError(.fileReadInvalidFileName) }
            soundPath = effect
            sound = try read(effect, suffix: "." + ext)
        } else {
            soundPath = ""
            sound = Data()
        }
    }

    @discardableResult
    func publish(in package: URL) throws -> [ImportedProjectOverlayAsset] {
        var files = [pagePath: page]
        if !soundPath.isEmpty { files[soundPath] = sound }
        return try Self.publish(files, in: package)
    }

    @discardableResult
    static func publish(_ files: [String: Data], in package: URL) throws -> [ImportedProjectOverlayAsset] {
        var created: [ImportedProjectOverlayAsset] = []
        do {
            for (path, data) in files {
                let url = try ProjectStore.destinationForArtwork(path, in: package)
                if FileManager.default.fileExists(atPath: url.path) {
                    guard url.resolvingSymlinksInPath() == url, try Data(contentsOf: url) == data
                    else { throw CocoaError(.fileWriteFileExists) }
                } else {
                    try data.write(to: url, options: .withoutOverwriting)
                    created.append(.init(relativePath: path, url: url))
                }
            }
            return created
        } catch {
            for file in created { try? FileManager.default.removeItem(at: file.url) }
            throw error
        }
    }
}
