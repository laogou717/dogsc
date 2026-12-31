import Foundation
import RecorderCore

extension TitleTemplate {
    static func suggestedName(_ text: String) -> String {
        let label = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        var name = String(label.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 1024 { name.removeLast() }
        return name.isEmpty ? appLocalized("组合标题") : name
    }

    /// Strip host identities and external links at the capture boundary. A
    /// built-in photograph is intentionally re-sampled at the destination cut.
    static func capture(_ selection: Set<EditorSelection>, project: RecorderProject,
                        sourceDurations: [UUID: Double], package: URL) throws -> Self {
        let timeline = project.timeline
        let session = RecordingSession(packageURL: package)
        func resolve(_ path: String) throws -> URL {
            guard let url = ProjectStore.resolveMediaPath(path, session: session) else { throw TitleIssue.missingAsset }
            return url
        }
        var value = Self(name: "")
        func saveMotion(_ source: AnimationClip, primary: Bool, framing: Framing? = nil) throws {
            var c = source
            c.mainTrackStyle = nil
            let original = try boundedFile(resolve(c.sourcePath), limit: maximumBytes)
            guard let html = String(data: original, encoding: .utf8) else { throw TitleIssue.invalidTemplate }
            var design: TitleDesign?
            if let role = c.titleSceneID {
                var artwork = try TitleDesign.read(html, sceneID: role)
                try artwork.restoreImages(in: html, to: &value)
                for index in artwork.layers.indices where artwork.layers[index].kind == .text {
                    let key = artwork.layers[index].key
                    if case let .string(text) = c.properties.removeValue(forKey: key) {
                        artwork.layers[index].text = text
                    }
                }
                design = artwork
                c.sourcePath = ""
                c.properties.removeValue(forKey: TitleDesign.nameKey)
            } else {
                guard HTMLMotion.isHTMLMotion(c.sourcePath), MotionPageResources.classify(html) != .external else {
                    throw TitleIssue.external
                }
                c.sourcePath = try value.add(original, type: "html")
                for (key, edit) in source.elementEdits {
                    if let image = edit.image { c.elementEdits[key]?.image = try value.add(picture(resolve(image)), type: "png") }
                }
            }
            if let sound = source.soundtrack {
                let url = try resolve(sound.path)
                let bytes = try Self.sound(url)
                if let scene = TitleScene.cue(for: bytes, preferring: source.titleScene) {
                    c.soundtrack?.path = scene.soundKey
                } else {
                    c.soundtrack?.path = try value.add(bytes, type: url.pathExtension.lowercased())
                }
            }
            if value.name.isEmpty {
                value.name = source.personalTitleName ?? source.titleSceneLabel ?? appLocalized("组合标题")
            }
            value.motions.append(.init(clip: c, design: design, primary: primary, framing: framing))
        }

        if selection.contains(where: { if case .primarySegment = $0 { true } else { false } }) {
            let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: sourceDurations)
            for segment in map.segments where selection.contains(.primarySegment(segment.id)) {
                guard let media = segment.media, let path = media.motionPath else { throw TitleIssue.unsupportedSelection }
                let timing = OverlayTiming(startTime: segment.outputStart, duration: segment.outputDuration)
                var c = AnimationClip(id: segment.id, timing: timing, sourcePath: path, width: 1, properties: media.properties)
                c.timeOffset = segment.sourceStart
                c.playbackRate = segment.playbackRate
                c.titleSceneID = media.titleSceneID
                c.cameraSlot = media.cameraSlot
                c.elementEdits = media.elementEdits
                let mix = timeline.primarySegmentAudioOverrides[segment.id]
                if mix?.videoAudio?.detachedGroup == nil, let soundPath = media.soundPath {
                    var sound = media.transferSound ?? VisualClipSound(path: soundPath)
                    sound.volume = mix?.systemVolume ?? sound.volume
                    sound.isMuted = mix?.isSystemMuted
                    c.soundtrack = sound
                }
                // Resolve the same occurrence as the programme renderer.
                // A full-frame cut without a style ignores the recording's zoom.
                let canvas = project.sceneProject(forSegmentID: segment.id).canvas
                let framing = Framing(scale: canvas.contentScale, x: canvas.contentPosition.x, y: canvas.contentPosition.y)
                try saveMotion(c, primary: true, framing: framing)
            }
        }
        for c in timeline.animationClips where selection.contains(.animation(c.id)) {
            try saveMotion(c, primary: false)
        }
        for var c in timeline.stickerClips where selection.contains(.sticker(c.id)) {
            c.mainTrackStyle = nil
            let url = try resolve(c.relativePath)
            let png = try Self.picture(url)
            c.relativePath = try value.add(png, type: "png")
            value.stickers.append(c)
            if value.name.isEmpty { value.name = c.titleCard?.text ?? c.annotationTitle ?? appLocalized("组合标题") }
        }
        for var c in timeline.audioClips where selection.contains(.audioClip(c.id)) {
            guard c.videoOrigin == nil else { throw TitleIssue.unsupportedSelection }
            let bytes = try excerpt(resolve(c.sourcePath), start: c.sourceStart, length: c.timing.duration * c.playbackRate)
            c.sourcePath = try value.add(bytes, type: "m4a")
            c.sourceStart = 0
            value.sounds.append(c)
        }
        guard value.itemCount == selection.count, let zero = value.times.map(\.startTime).min() else {
            throw TitleIssue.unsupportedSelection
        }
        for i in value.motions.indices { value.motions[i].clip.timing.startTime -= zero }
        for i in value.stickers.indices { value.stickers[i].timing.startTime -= zero }
        for i in value.sounds.indices { value.sounds[i].timing.startTime -= zero }
        value.name = suggestedName(value.name)
        try value.check()
        return value
    }
}

extension EditorStore {
    var selectedTitleItems: Set<EditorSelection> {
        let group = groupSelection.union(selectedPrimarySegmentIDs.map(EditorSelection.primarySegment))
        if !group.isEmpty { return group }
        if let selection { return [selection] }
        return []
    }

    func canSaveTitle(_ targets: Set<EditorSelection>) -> Bool {
        let timeline = project.timeline
        var hasVisual = false
        var primaryCount = 0
        for item in targets {
            switch item {
            case let .primarySegment(id):
                primaryCount += 1
                if primaryCount > 1 || timeline.recordingSegment(id: id)?.media?.motionPath == nil { return false }
                hasVisual = true
            case .animation, .sticker: hasVisual = true
            case let .audioClip(id):
                if timeline.audioClips.first(where: { $0.id == id })?.videoOrigin != nil { return false }
            default: return false
            }
        }
        return hasVisual
    }

    func captureTitle(_ targets: Set<EditorSelection>) async throws -> TitleTemplate {
        try commitInteraction()
        guard let package = ProjectFiles.package, canSaveTitle(targets) else { throw TitleIssue.unsupportedSelection }
        let before = project
        let durations = recordingDurations()
        let result = try await Task.detached(priority: .userInitiated) {
            try TitleTemplate.capture(targets, project: before, sourceDurations: durations, package: package)
        }.value
        try Task.checkCancellation()
        guard project.timeline == before.timeline, package == ProjectFiles.package else { throw TitleIssue.changed }
        return result
    }
}
