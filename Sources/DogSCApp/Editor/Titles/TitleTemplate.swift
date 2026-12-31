import AVFoundation
import Foundation
import ImageIO
import RecorderCore
import UniformTypeIdentifiers

enum TitleIssue: LocalizedError {
    case invalidTemplate, version, empty, unsupportedSelection, missingAsset, tooLarge, changed, noSpace, name, external, image, audio
    var errorDescription: String? {
        switch self {
        case .invalidTemplate: appLocalized("无法读取标题模板，请检查文件是否完整。")
        case .version: appLocalized("此模板需要更新版本的 DogSC。")
        case .empty: appLocalized("请至少添加一个可见的标题元素。")
        case .unsupportedSelection: appLocalized("请选择标题、贴图、独立动效和音效。主轨标题需覆盖整组片段。")
        case .missingAsset: appLocalized("模板的图片或音效不可用，请重新选择。")
        case .tooLarge: appLocalized("模板过大，请减少图片或缩短音效。")
        case .changed: appLocalized("项目或模板已更改，请重新打开后再试。")
        case .noSpace: appLocalized("主轨时长不足，无法放下整组标题。请先延长主轨。")
        case .name: appLocalized("请输入 1 到 64 个字符作为模板名称。")
        case .external: appLocalized("此动效引用了外部资源，请先将图片、字体和音效嵌入动效再保存。")
        case .image: appLocalized("请选择一张可读取的静态图片。")
        case .audio: appLocalized("请选择可读取的短音效文件。")
        }
    }
}

/// One standalone file per template. File names inside a document are content
/// keys only, never paths to resolve against the host or a previous project.
struct TitleTemplate: Codable, Equatable, Sendable {
    struct Motion: Codable, Equatable, Sendable {
        var clip: AnimationClip
        /// nil is a self-contained user-authored HTML motion.
        var design: TitleDesign?
        var primary = false
        var framing: Framing?
    }
    struct Framing: Codable, Equatable, Sendable {
        var scale: Double
        var x: Double
        var y: Double
    }
    var name: String
    var motions: [Motion] = []
    var stickers: [StickerClip] = []
    var sounds: [AudioClip] = []
    var files: [String: Data] = [:]

    static let maximumBytes = 64 * 1024 * 1024
    static let maximumAssetBytes = 16 * 1024 * 1024
    static let maximumPayloadBytes = 45 * 1024 * 1024
    static let audioTypes: Set<String> = ["m4a", "mp3", "wav", "aif", "aiff", "caf", "aac", "flac"]
    static let fileExtension = "dogsctitle"
    var hasScripts: Bool { motions.contains { $0.design == nil } }
    var primary: Motion? { motions.first(where: \.primary) }
    var isSingleDesign: Bool { motions.count == 1 && motions[0].design != nil && stickers.isEmpty && sounds.isEmpty }
    var itemCount: Int { motions.count + stickers.count + sounds.count }
    var times: [OverlayTiming] { motions.map(\.clip.timing) + stickers.map(\.timing) + sounds.map(\.timing) }
    var duration: Double { times.map(\.endTime).max() ?? 0 }
    var poster: Double {
        if let first = primary ?? motions.first {
            let c = first.clip
            let p = first.design?.scene?.definition.poster ?? c.timing.duration * c.playbackRate * 0.62 + c.timeOffset
            return c.timing.startTime + min(max((p - c.timeOffset) / c.playbackRate, 0), c.timing.duration * 0.85)
        }
        guard let first = stickers.first else { return 0 }
        return first.timing.startTime + 0.58 * first.timing.duration
    }

    static func builtIn(_ scene: TitleScene) -> Self {
        let name = appLocalized(scene.definition.name)
        var clip = AnimationClip(timing: .init(startTime: 0, duration: scene.definition.duration), sourcePath: "", width: 1)
        clip.titleSceneID = scene.rawValue
        clip.soundtrack = .init(path: scene.soundKey)
        if scene == .blackout { clip.soundtrack?.isMuted = true }
        return .init(name: name, motions: [.init(clip: clip, design: .init(scene: scene), primary: !scene.isOverlay)])
    }

    static func blank() -> Self {
        var clip = AnimationClip(timing: .init(startTime: 0, duration: 3), sourcePath: "", width: 1)
        clip.titleSceneID = TitleDesign.customID
        let title = TitleDesign.Layer.make(.text)
        return .init(name: appLocalized("我的标题"), motions: [.init(clip: clip, design: .init(layers: [title]))])
    }

    var referencedFiles: Set<String> {
        var keys = Set(stickers.map(\.relativePath) + sounds.map(\.sourcePath))
        for motion in motions {
            if let design = motion.design {
                keys.formUnion(design.imageKeys)
            } else {
                keys.insert(motion.clip.sourcePath)
                keys.formUnion(motion.clip.elementEdits.values.compactMap(\.image))
            }
            if let path = motion.clip.soundtrack?.path, TitleScene(soundKey: path) == nil {
                keys.insert(path)
            }
        }
        return keys
    }

    mutating func pruneFiles() {
        let keep = referencedFiles
        files = files.filter { keep.contains($0.key) }
    }

    @discardableResult
    mutating func add(_ data: Data, type: String) throws -> String {
        guard !data.isEmpty, data.count <= Self.maximumAssetBytes else { throw TitleIssue.tooLarge }
        let key = EditorStickerLibrary.digest(data) + "." + type
        if files[key] == nil {
            guard files.values.reduce(data.count, { $0 + $1.count }) <= Self.maximumPayloadBytes else { throw TitleIssue.tooLarge }
            files[key] = data
        }
        return key
    }

    static func boundedFile(_ url: URL, limit: Int = maximumAssetBytes) throws -> Data {
        guard url.isFileURL else { throw TitleIssue.missingAsset }
        var url = url
        url.removeAllCachedResourceValues()
        let facts = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard facts.isRegularFile == true, facts.isSymbolicLink != true else { throw TitleIssue.missingAsset }
        guard let size = facts.fileSize, size > 0, size <= limit else { throw TitleIssue.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: size + 1), bytes.count == size else { throw TitleIssue.changed }
        return bytes
    }

    /// Re-encode and strip file metadata. The PNG inside a shared template
    /// never includes the original file path, EXIF or a link to a photo library.
    static func picture(_ url: URL) throws -> Data {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2560
              ] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw TitleIssue.image }
        return try EditorStickerLibrary.png(image)
    }

    static func sound(_ url: URL) throws -> Data {
        guard url.isFileURL, audioTypes.contains(url.pathExtension.lowercased()),
              let file = try? AVAudioFile(forReading: url), file.length > 0,
              file.processingFormat.sampleRate > 0 else { throw TitleIssue.audio }
        return try boundedFile(url)
    }

    func check() throws {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 64, clean.utf8.count <= 1024,
              !name.contains(where: \.isNewline) else { throw TitleIssue.name }
        guard !motions.isEmpty || !stickers.isEmpty else { throw TitleIssue.empty }
        guard itemCount <= 96, motions.count <= 24, files.count <= 128,
              referencedFiles == Set(files.keys), times.map(\.startTime).min() == 0,
              times.allSatisfy({ $0.startTime >= 0 && $0.duration > 0 && $0.endTime <= 600.000_001 }),
              motions.filter(\.primary).count <= 1 else { throw TitleIssue.invalidTemplate }
        if let c = primary?.clip {
            guard c.timing.startTime == 0, abs(c.timing.duration - duration) < 0.000_001,
                  (1...100).contains(c.playbackRate), c.timeOffset + c.playbackRate * c.timing.duration <= 3600 else { throw TitleIssue.unsupportedSelection }
        }
        let ids = motions.map(\.clip.id) + stickers.map(\.id) + sounds.map(\.id)
        guard Set(ids).count == ids.count else { throw TitleIssue.invalidTemplate }
        // Generated pages embed their images. Count every use of the
        // same image in a composition, even though the archive deduplicates it.
        var uses = [String: Int]()
        for part in motions {
            let keys = part.design?.imageKeys ?? Set(part.clip.elementEdits.values.compactMap(\.image))
            for key in keys { uses[key, default: 0] += 1 }
        }
        guard files.values.reduce(0, { $0 + $1.count }) <= Self.maximumPayloadBytes else { throw TitleIssue.tooLarge }
        var pixels = 0, embedded = 0
        var soundLengths = [String: Double]()
        for (key, bytes) in files {
            let ext = (key as NSString).pathExtension
            guard !bytes.isEmpty, bytes.count <= Self.maximumAssetBytes,
                  key == EditorStickerLibrary.digest(bytes) + "." + ext else { throw TitleIssue.invalidTemplate }
            if ext == "png" {
                guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                      CGImageSourceGetType(src) as String? == UTType.png.identifier,
                      CGImageSourceGetCount(src) == 1,
                      let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                      let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
                      (1...8192).contains(w), (1...8192).contains(h), w * h <= 12_000_000,
                      CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) != nil,
                      CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else { throw TitleIssue.image }
                let factor = max(uses[key, default: 0], 1)
                pixels += w * h * factor
                embedded += bytes.count * factor
                guard pixels <= 64_000_000, embedded <= 64 * 1024 * 1024 else { throw TitleIssue.tooLarge }
            } else if ext == "html" {
                guard let html = String(data: bytes, encoding: .utf8), html.contains("<"),
                      MotionPageResources.classify(html) != .external else { throw TitleIssue.external }
            } else {
                guard Self.audioTypes.contains(ext) else { throw TitleIssue.invalidTemplate }
                soundLengths[key] = try Self.checkSound(bytes, ext: ext)
            }
        }
        for part in motions {
            let c = part.clip
            guard c.mainTrackStyle == nil, c.cameraSlot?.isValid != false,
                  abs(c.position.x) <= 10, abs(c.position.y) <= 10,
                  (0.001...10).contains(c.width), (0...1).contains(c.opacity), (-10000...10000).contains(c.layerIndex),
                  (0...86400).contains(c.timeOffset), (0.01...100).contains(c.playbackRate),
                  c.properties.count <= 256, c.elementEdits.count <= 1024 else { throw TitleIssue.invalidTemplate }
            if let framing = part.framing {
                guard (0.05...8).contains(framing.scale), (0...1).contains(framing.x), (0...1).contains(framing.y) else {
                    throw TitleIssue.invalidTemplate
                }
            }
            for (key, value) in c.properties {
                guard key.utf8.count <= 256 else { throw TitleIssue.invalidTemplate }
                switch value {
                case let .number(n): guard abs(n) <= 1e9 else { throw TitleIssue.invalidTemplate }
                case let .string(s): guard s.utf8.count <= 32_768 else { throw TitleIssue.invalidTemplate }
                default: break
                }
            }
            if let d = part.design {
                try d.check()
                guard c.sourcePath.isEmpty, c.titleSceneID == d.sceneID, c.elementEdits.isEmpty,
                      d.imageKeys.allSatisfy({ $0.hasSuffix(".png") }) else { throw TitleIssue.invalidTemplate }
                guard d.scene != nil || d.layers.contains(where: {
                    $0.opacity > 0 && $0.delay < c.timeOffset + c.timing.duration * c.playbackRate &&
                    ($0.kind != .text || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }) else { throw TitleIssue.empty }
            } else {
                guard c.titleSceneID == nil, c.sourcePath.hasSuffix(".html"),
                      c.elementEdits.allSatisfy({ key, edit in
                          key.utf8.count <= 1024 && edit.image?.hasSuffix(".png") != false &&
                          abs(edit.dx) <= 100_000 && abs(edit.dy) <= 100_000 &&
                          (0.001...100).contains(edit.scale) && (0...1).contains(edit.opacity) &&
                          abs(edit.rotation) <= 36_000 && (edit.text?.utf8.count ?? 0) <= 32_768 &&
                          (0...10_000).contains(edit.radius ?? 0) && (0...10_000).contains(edit.strokeWidth ?? 0)
                      })
                else { throw TitleIssue.invalidTemplate }
            }
            if let sound = c.soundtrack {
                guard TitleScene(soundKey: sound.path) != nil || Self.audioTypes.contains((sound.path as NSString).pathExtension),
                      (0...1).contains(sound.volume), (0...600).contains(sound.fadeIn),
                      (0...600).contains(sound.fadeOut) else { throw TitleIssue.invalidTemplate }
            }
        }
        for c in stickers {
            guard c.relativePath.hasSuffix(".png"), c.mainTrackStyle == nil, (-10000...10000).contains(c.layerIndex),
                  abs(c.position.x) <= 10, abs(c.position.y) <= 10, (0.001...10).contains(c.width),
                  abs(c.rotationDegrees) <= 36000, (0...86400).contains(c.sourceStart), (0.01...100).contains(c.playbackRate),
                  c.design == nil || c.titleCard == nil else { throw TitleIssue.invalidTemplate }
            if let card = c.titleCard { _ = try EditorTitleArtwork.normalized(card) }
            if let design = c.design { _ = try design.checked() }
        }
        for c in sounds {
            guard c.videoOrigin == nil, let length = soundLengths[c.sourcePath], c.sourceStart < length,
                  (0...4).contains(c.volume), (0...600).contains(c.fadeIn), (0...600).contains(c.fadeOut),
                  (0...86400).contains(c.sourceStart), (0.01...100).contains(c.playbackRate),
                  (-10000...10000).contains(c.lane) else { throw TitleIssue.invalidTemplate }
        }
        var test = ProjectTimeline()
        test.stickerClips = stickers
        try ProjectTimelineEditing.validate(test)
    }

    private static func checkSound(_ bytes: Data, ext: String) throws -> Double {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try bytes.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              (8000...384000).contains(file.processingFormat.sampleRate),
              (1...8).contains(file.processingFormat.channelCount) else { throw TitleIssue.audio }
        return Double(file.length) / file.processingFormat.sampleRate
    }
}

extension TitleScene {
    var soundKey: String { "effect:" + rawValue }
    init?(soundKey: String) {
        guard soundKey.hasPrefix("effect:") else { return nil }
        self.init(rawValue: String(soundKey.dropFirst(7)))
    }
}
