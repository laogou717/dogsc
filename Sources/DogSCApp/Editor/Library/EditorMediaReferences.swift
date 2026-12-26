import AVFoundation
import RecorderCore

extension AudioClipKind {
    static func forAsset(at path: String) -> Self {
        let prefix = "assets/voiceover-"
        if path.hasPrefix(prefix), path.hasSuffix(".m4a"),
           UUID(uuidString: String(path.dropFirst(prefix.count).dropLast(4))) != nil { return .voiceover }
        return EditorSoundCue.bundledCopy(at: path)?.kind ?? .music
    }

    var title: String {
        switch self {
        case .music: appLocalized("音乐")
        case .effect: appLocalized("音效")
        case .voiceover: appLocalized("旁白")
        }
    }
}

/// The bin, clip list and timeline should refer to the same take by the same
/// name. Build the index once for a batch, never while drawing individual cells.
@MainActor
struct EditorClipNames {
    private let names: [String: String]

    init(_ assets: [MediaAsset]) {
        names = Dictionary(assets.lazy.map { ($0.path, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    }

    func video(_ clip: VideoClip, in project: RecorderProject) -> String {
        if clip.isFreezeFrame { return appLocalized("定格") }
        if let recording = clip.recordingSourceID { return RecordingSourcePresentation.name(recording, in: project) }
        return names[clip.sourcePath] ?? filename(clip.sourcePath)
    }

    func audio(_ clip: AudioClip) -> String {
        if let origin = clip.videoOrigin { return appLocalized(origin.microphone ? "麦克风" : "视频原声") }
        if let name = names[clip.sourcePath] { return name }
        let name = filename(clip.sourcePath)
        if !name.isEmpty && UUID(uuidString: name) == nil { return name }
        return clip.kind.title
    }

    func image(_ path: String, fallback: @autoclosure () -> String? = nil) -> String {
        names[path] ?? fallback() ?? filename(path)
    }

    private func filename(_ path: String) -> String {
        path.isEmpty ? "" : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
}

extension RecorderProject {
    /// Earlier recording imports cloned the source bin alongside the recording.
    /// Only set aside old, unfiled copies whose import no longer has a recording.
    /// This is a presentation decision; the project and files stay intact.
    var legacyRecordingAssetIDs: Set<UUID> {
        func importRoot(_ path: String) -> UUID? {
            guard path.hasPrefix("Sources/") else { return nil }
            let parts = path.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count == 4, parts[2] == "Project" || parts[2] == "External" else { return nil }
            return UUID(uuidString: String(parts[1]))
        }

        guard timeline.mediaAssets.contains(where: { $0.path.hasPrefix("Sources/") }) else { return [] }
        let active = Set(sources.compactMap { importRoot($0.media.screen.relativePath) })
        var candidates = Set<UUID>()
        for asset in timeline.mediaAssets {
            guard asset.importedAt < createdAt, let root = importRoot(asset.path), !active.contains(root),
                  timeline.mediaFolders.location(of: asset.id) == nil else { continue }
            candidates.insert(asset.id)
        }
        guard !candidates.isEmpty else { return [] }
        return candidates.subtracting(usedBinAssetIDs)
    }

    var usedBinAssetIDs: Set<UUID> {
        let backgrounds = Set(sceneBackgroundSources.compactMap { source -> String? in
            switch source {
            case let .projectImage(path), let .projectVideo(path),
                 let .systemImage(path), let .systemVideo(path): return ProjectFiles.portable(path)
            default: return nil
            }
        })
        return timeline.usedBinAssetIDs(including: backgrounds)
    }
}

extension EditorStore {
    var hiddenRecordingAssetIDs: Set<UUID> {
        mediaSelection.showsLegacyRecordingAssets ? [] : project.legacyRecordingAssetIDs
    }

    var projectBinAssets: [MediaAsset] {
        let hidden = hiddenRecordingAssetIDs
        let assets = project.timeline.mediaAssets
        return hidden.isEmpty ? assets : assets.filter { !hidden.contains($0.id) }
    }
}

/// A bin entry can be the picture, the clock movie, or the audio of a clip.
/// Never replace a still's clock movie with the original image.
extension ProjectTimeline {
    var usedMediaPaths: Set<String> {
        var paths = Set<String>()
        func add(_ path: String?) { if let path { paths.insert(path) } }
        func addAudio(_ attachment: VideoAudioAttachment?) {
            switch attachment {
            case .linked(let clips), .detached(_, .some(let clips)): clips.forEach { add($0.sourcePath) }
            default: break
            }
        }
        for clip in animationClips {
            add(clip.sourcePath); add(clip.soundtrack?.path)
            clip.elementEdits.values.forEach { add($0.image) }
        }
        for clip in videoClips { add(clip.sourcePath); addAudio(clip.videoAudio) }
        for clip in audioClips { add(clip.sourcePath) }
        for clip in stickerClips { add(clip.relativePath) }
        for override in primarySegmentAudioOverrides.values { addAudio(override.videoAudio) }
        if case let .edited(segments) = sourceSequence {
            for segment in segments {
                guard let media = segment.media else { continue }
                add(media.path); add(media.motionPath); add(media.imagePath)
                add(media.soundPath); add(media.transferSound?.path)
                media.elementEdits.values.forEach { add($0.image) }
            }
        }
        return paths
    }

    /// Resolve old absolute paths and current package-relative paths alike.
    func usedBinAssetIDs(including otherPaths: Set<String> = []) -> Set<UUID> {
        let used = usedMediaPaths.union(otherPaths)
        guard !used.isEmpty else { return [] }
        let resolved = Set(used.map { ProjectFiles.url($0).standardizedFileURL.path })
        return Set(mediaAssets.lazy.filter {
            used.contains($0.path) || resolved.contains(ProjectFiles.url($0.path).standardizedFileURL.path)
        }.map(\.id))
    }

    /// Prepare the entire replacement before creating one undo command. A
    /// short source must not silently roll subsequent clips or lose edits.
    func relinking(_ asset: MediaAsset, to path: String, fileEnd: Double?, aspect: Double? = nil) throws -> Self {
        let old = asset.path
        guard let index = mediaAssets.firstIndex(where: { $0.id == asset.id && $0.path == old }) else { return self }
        var next = self
        next.mediaAssets[index].path = path
        func relinkEdits(_ edits: inout [String: MotionElementEdit]) {
            for key in edits.keys where edits[key]?.image == old { edits[key]?.image = path }
        }
        func relinkMotion(_ clip: inout AnimationClip) {
            if clip.sourcePath == old { clip.sourcePath = path }
            if clip.soundtrack?.path == old { clip.soundtrack?.path = path }
            relinkEdits(&clip.elementEdits)
        }
        func relinkVideo(_ clip: inout VideoClip) {
            if clip.sourcePath == old {
                clip.sourcePath = path
                clip.sourceFileEnd = fileEnd
                if let aspect, aspect > 0 { clip.aspect = 1 / aspect }
            }
            clip.videoAudio?.relinkSource(from: old, to: path)
        }
        for i in next.animationClips.indices { relinkMotion(&next.animationClips[i]) }
        for i in next.videoClips.indices {
            let affected = next.videoClips[i].sourcePath == old
            relinkVideo(&next.videoClips[i])
            if affected { try next.videoClips[i].validateSourceRange() }
        }
        for i in next.audioClips.indices where next.audioClips[i].sourcePath == old {
            next.audioClips[i].sourcePath = path
        }
        for id in next.primarySegmentAudioOverrides.keys {
            next.primarySegmentAudioOverrides[id]?.videoAudio?.relinkSource(from: old, to: path)
        }
        if case var .edited(segments) = next.sourceSequence {
            for i in segments.indices {
                guard var media = segments[i].media else { continue }
                if media.imagePath == old {
                    media.imagePath = path
                    if let aspect { media.sourceAspectRatio = aspect }
                }
                if media.motionPath == old { media.motionPath = path }
                if media.soundPath == old { media.soundPath = path }
                if media.transferSound?.path == old { media.transferSound?.path = path }
                relinkEdits(&media.elementEdits)
                if media.path == old, media.motionPath == nil, media.imagePath == nil {
                    if media.stillRole == nil, let fileEnd {
                        guard segments[i].sourceEnd <= fileEnd + VideoClip.sourceTimeTolerance else {
                            throw VideoSourceError.invalidRange(name: asset.name)
                        }
                        media.fileDuration = fileEnd
                    }
                    media.path = path
                    if let aspect { media.sourceAspectRatio = aspect }
                }
                switch media.overlayOrigin {
                case .video(var clip): relinkVideo(&clip); media.overlayOrigin = .video(clip)
                case .animation(var clip): relinkMotion(&clip); media.overlayOrigin = .animation(clip)
                default: break
                }
                segments[i].media = media
            }
            next.sourceSequence = .edited(segments)
        }
        return next
    }
}
