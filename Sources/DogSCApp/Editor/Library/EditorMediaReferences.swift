import AVFoundation
import RecorderCore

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
