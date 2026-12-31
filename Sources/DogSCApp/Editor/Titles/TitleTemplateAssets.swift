import CoreGraphics
import Foundation
import RecorderCore

/// Materialize the document into ordinary project assets. This is also the
/// source of the gallery preview, which uses a private temporary directory.
struct TitleTemplateAssets: Sendable {
    var parts: [TitleTemplate.Motion] = []
    var stickers: [StickerClip] = []
    var sounds: [AudioClip] = []
    var files: [String: Data] = [:]

    init(_ template: TitleTemplate, photos: [UUID: String] = [:]) throws {
        try template.check()
        func data(_ key: String) throws -> Data {
            guard let bytes = template.files[key] else { throw TitleIssue.missingAsset }
            return bytes
        }
        func materialize(_ key: String) throws -> String {
            // All keys have been validated as SHA-256 plus a known extension.
            let path = "assets/title-part-" + key
            files[path] = try data(key)
            return path
        }
        for var motion in template.motions {
            try Task.checkCancellation()
            var clip = motion.clip
            let base = "assets/title-" + (motion.design?.sceneID ?? "motion") + "-"
            if let design = motion.design {
                let page = try design.page(duration: motion.sourceLength, overlay: !motion.primary,
                    still: photos[clip.id], files: template.files)
                guard page.count <= TitleTemplate.maximumBytes else { throw TitleIssue.tooLarge }
                clip.sourcePath = base + EditorStickerLibrary.digest(page) + ".html"
                if template.isSingleDesign || design.scene == nil {
                    clip.properties[TitleDesign.nameKey] = .string(template.name)
                }
                if design.scene == nil { clip.properties[TitleDesign.durationKey] = .number(motion.sourceLength) }
                files[clip.sourcePath] = page
            } else {
                // A shared page must remain self-contained after insertion,
                // including if it constructs a URL dynamically during playback.
                let html = String(decoding: try data(clip.sourcePath), as: UTF8.self)
                let page = Data(HTMLMotionRenderer.isolatedHTML(html).utf8)
                clip.sourcePath = base + EditorStickerLibrary.digest(page) + ".html"
                files[clip.sourcePath] = page
                for (id, edit) in clip.elementEdits {
                    if let key = edit.image { clip.elementEdits[id]?.image = try materialize(key) }
                }
            }
            if var sound = clip.soundtrack {
                let bytes: Data
                let suffix: String
                if let preset = TitleScene(soundKey: sound.path) {
                    bytes = try Data(contentsOf: preset.soundURL)
                    suffix = "m4a"
                } else {
                    bytes = try data(sound.path)
                    suffix = (sound.path as NSString).pathExtension
                }
                sound.path = base + EditorStickerLibrary.digest(bytes) + "." + suffix
                files[sound.path] = bytes
                clip.soundtrack = sound
            }
            motion.clip = clip
            parts.append(motion)
        }
        for var sticker in template.stickers {
            sticker.relativePath = try materialize(sticker.relativePath)
            stickers.append(sticker)
        }
        for var sound in template.sounds {
            sound.sourcePath = try materialize(sound.sourcePath)
            sounds.append(sound)
        }
    }

    func publish(in package: URL) throws {
        try TitleSceneAssets.publish(files, in: package)
    }
}

extension TitleDesign {
    static let durationKey = "dogscTitleDuration"
}

extension TitleTemplate.Motion {
    var sourceLength: TimeInterval {
        if let scene = design?.scene { return scene.definition.duration }
        if case let .number(value) = clip.properties[TitleDesign.durationKey], value > 0 { return value }
        return clip.timeOffset + clip.timing.duration * clip.playbackRate
    }

    /// Primary framing positions the free space at either edge. Overlay
    /// coordinates describe the centre of the rendered page.
    var previewPose: (x: Double, y: Double, width: Double) {
        guard primary else { return (clip.position.x, clip.position.y, clip.width) }
        let scale = min(max(framing?.scale ?? 1, 0.25), 4)
        return ((1 - scale) * (framing?.x ?? 0.5) + scale / 2,
                (1 - scale) * (framing?.y ?? 0.5) + scale / 2, scale)
    }

    var needsPhoto: Bool {
        design?.style.picture == nil && design?.scene?.background(overlay: !primary) == .cutPhoto
    }

    mutating func resize(to duration: Double) {
        clip.timing.duration = duration
        if design?.scene == nil {
            clip.properties[TitleDesign.durationKey] = .number(clip.timeOffset + duration * clip.playbackRate)
        }
        clip.updateTitleSpan()
    }
}

extension TitleTemplate {
    /// The destination is an override only for a single title. Groups keep
    /// all their original roles and clocks, including their optional main cut.
    func placedOnMain(_ requested: Bool?) throws -> Self {
        guard let requested, requested != (primary != nil) else { return self }
        guard isSingleDesign, !requested || motions[0].clip.playbackRate >= 1 else {
            throw TitleIssue.unsupportedSelection
        }
        var t = self
        t.motions[0].primary = requested
        if !requested {
            let pose = motions[0].previewPose
            t.motions[0].clip.position = .init(x: pose.x, y: pose.y)
            t.motions[0].clip.width = pose.width
            t.motions[0].framing = nil
        } else if requested {
            let clip = motions[0].clip
            let scale = min(max(clip.width, 0.25), 4)
            func alignment(_ centre: Double) -> Double {
                guard abs(scale - 1) > 0.000_001 else { return 0.5 }
                return max(0, min(1, (centre - scale / 2) / (1 - scale)))
            }
            t.motions[0].framing = .init(scale: scale, x: alignment(clip.position.x), y: alignment(clip.position.y))
        }
        return t
    }
}
