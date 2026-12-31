import Foundation

/// Presentation saved while an authored visual changes track roles.
public struct MainTrackVisualStyle: Codable, Equatable, Sendable {
    public var usesFrameStyle: Bool
    public var screenAppearance: ScreenCardAppearance?
    public var sceneStyle: SegmentSceneStyle?
}

public struct VisualClipSound: Codable, Equatable, Sendable {
    public var path: String
    public var volume: Double
    /// Separate from gain so turning an effect back on restores the mix.
    /// On the primary track this flag lives in PrimarySegmentAudioOverrides.
    public var isMuted: Bool?
    public var fadeIn: TimeInterval
    public var fadeOut: TimeInterval

    public init(path: String, volume: Double = 1, fadeIn: TimeInterval = 0, fadeOut: TimeInterval = 0) {
        self.path = path; self.volume = volume; self.fadeIn = fadeIn; self.fadeOut = fadeOut
    }
}

public enum TransferableVisualClip: Codable, Equatable, Sendable {
    case video(VideoClip)
    case animation(AnimationClip)
    case sticker(StickerClip)

    public var id: UUID {
        switch self { case let .video(c): c.id; case let .animation(c): c.id; case let .sticker(c): c.id }
    }
    public var timing: OverlayTiming {
        switch self { case let .video(c): c.timing; case let .animation(c): c.timing; case let .sticker(c): c.timing }
    }
    public var sourceStart: TimeInterval {
        switch self { case let .video(c): c.sourceStart; case let .animation(c): c.timeOffset; case let .sticker(c): c.sourceStart }
    }
    public var playbackRate: Double {
        switch self { case let .video(c): c.playbackRate; case let .animation(c): c.playbackRate; case let .sticker(c): c.playbackRate }
    }
    public var mainTrackStyle: MainTrackVisualStyle? {
        switch self { case let .video(c): c.mainTrackStyle; case let .animation(c): c.mainTrackStyle; case let .sticker(c): c.mainTrackStyle }
    }

    public static func find(_ id: UUID, in timeline: ProjectTimeline) -> Self? {
        if let c = timeline.videoClips.first(where: { $0.id == id }) { return .video(c) }
        if let c = timeline.animationClips.first(where: { $0.id == id }) { return .animation(c) }
        if let c = timeline.stickerClips.first(where: { $0.id == id }) { return .sticker(c) }
        return nil
    }
}

public enum VisualTrackTransferError: Error {
    case unsupportedClip, insufficientMainDuration
}

public enum VisualTrackTransfer {
    /// Source metadata supplied by the app when lifting a recording segment
    /// (primary or imported `RecordingSource`) from the main track up to an
    /// overlay video layer.
    public struct RecordingOverlayInfo: Equatable, Sendable {
        public let sourceID: UUID
        public let sourcePath: String
        public let fileDuration: TimeInterval
        public let aspect: Double
        public let recordingAudio: VideoAudioAttachment?

        public init(
            sourceID: UUID,
            sourcePath: String,
            fileDuration: TimeInterval,
            aspect: Double,
            recordingAudio: VideoAudioAttachment? = nil
        ) {
            self.sourceID = sourceID
            self.sourcePath = sourcePath
            self.fileDuration = fileDuration
            self.aspect = aspect
            self.recordingAudio = recordingAudio
        }
    }

    /// A cross-track move ripples the other tracks. Keep the video's detached
    /// sounds out of that edit so their source ranges and reattachment IDs survive.
    private struct DetachedAudio {
        let group: UUID
        let clips: [AudioClip]

        init?(_ attachment: VideoAudioAttachment?, takingFrom timeline: inout ProjectTimeline) {
            guard let group = attachment?.detachedGroup else { return nil }
            let clips = timeline.audioClips.filter { $0.videoOrigin?.group == group }
            guard !clips.isEmpty else { return nil }
            self.group = group
            self.clips = clips
            timeline.audioClips.removeAll { $0.videoOrigin?.group == group }
        }

        /// Call before attaching the moved video at its destination. A group
        /// shared with other split occurrences keeps its own timeline placement.
        func place(in timeline: inout ProjectTimeline, movingBy delta: TimeInterval, outputDuration: TimeInterval) {
            var shift = timeline.hasDetachedVideo(group: group) ? 0 : delta
            // Slide the sounds together at a programme edge when they fit as a group.
            if let first = clips.map(\.timing.startTime).min(), let last = clips.map(\.timing.endTime).max(),
               last - first <= outputDuration {
                shift = min(max(shift, -first), outputDuration - last)
            }
            for var clip in clips {
                let latestStart = max(0, outputDuration - clip.timing.duration)
                clip.timing.startTime = min(max(0, clip.timing.startTime + shift), latestStart)
                timeline.audioClips.append(clip)
            }
        }
    }

    /// Source is removed before the insertion ripples the remaining tracks.
    /// Media preparation (stand-in/image video) is owned by the app, not this edit.
    public static func moveToMain(_ id: UUID, media prepared: InsertedMedia, at time: TimeInterval,
                                  in original: ProjectTimeline, sourceDurations: [UUID: TimeInterval]) throws -> ProjectTimeline {
        guard let clip = TransferableVisualClip.find(id, in: original) else { throw VisualTrackTransferError.unsupportedClip }
        var timeline = original
        var detachedAudio: DetachedAudio?
        var media = prepared
        media.overlayOrigin = clip
        media.usesFrameStyle = clip.mainTrackStyle?.usesFrameStyle ?? false
        media.screenAppearance = clip.mainTrackStyle?.screenAppearance ?? media.screenAppearance
        switch clip {
        case let .animation(c):
            media.cameraSlot = c.cameraSlot
            media.titleSceneID = c.titleSceneID
            media.motionPath = c.sourcePath; media.properties = c.properties; media.elementEdits = c.elementEdits
            media.soundPath = c.soundtrack?.path; media.transferSound = c.soundtrack
            media.transferSound?.isMuted = nil
        case let .video(c):
            if c.isFreezeFrame { media.stillRole = .freeze }
            else { media.transferSound = VisualClipSound(path: c.sourcePath, volume: c.volume) }
            detachedAudio = DetachedAudio(c.videoAudio, takingFrom: &timeline)
        case .sticker: break
        }
        timeline.videoClips.removeAll { $0.id == id }
        timeline.animationClips.removeAll { $0.id == id }
        timeline.stickerClips.removeAll { $0.id == id }
        var segment: RecordingSegment
        if case let .video(c) = clip, let sourceID = c.recordingSourceID, sourceDurations[sourceID] != nil {
            segment = RecordingSegment(
                id: id,
                sourceStart: c.sourceStart,
                sourceDuration: c.timing.duration * c.playbackRate,
                playbackRate: c.playbackRate,
                media: nil,
                sourceID: sourceID,
                sceneStyle: c.mainTrackStyle?.sceneStyle
            )
        } else {
            segment = RecordingSegment(id: id, sourceStart: clip.sourceStart,
                sourceDuration: clip.timing.duration * clip.playbackRate, playbackRate: clip.playbackRate,
                media: media, sceneStyle: clip.mainTrackStyle?.sceneStyle)
        }
        if case let .video(video) = clip { segment.mediaRotation = video.mediaRotation }
        var result = try ProjectTimelineEditing.insertPrimarySegments(in: timeline, segments: [segment],
            atOutputTime: time, sourceDurations: sourceDurations)
        if case let .animation(c) = clip, c.soundtrack?.isMuted == true {
            result.primarySegmentAudioOverrides[id] = PrimarySegmentAudioOverrides(isSystemMuted: true)
        }
        if let detachedAudio {
            let map = try TimelineMap(sourceSequence: result.sourceSequence, sourceDurations: sourceDurations)
            guard let placed = map.segments.first(where: { $0.id == id }) else {
                throw ProjectTimelineEditingError.segmentNotFound(id)
            }
            detachedAudio.place(in: &result, movingBy: placed.outputStart - clip.timing.startTime,
                                outputDuration: map.outputDuration)
        }
        if case let .video(video) = clip, let attachment = video.videoAudio {
            var settings = PrimarySegmentAudioOverrides(systemVolume: video.volume, isSystemMuted: false)
            if video.recordingSourceID != nil {
                settings.microphoneVolume = video.volume
                settings.isMicrophoneMuted = false
            }
            settings.videoAudio = attachment
            result.primarySegmentAudioOverrides[id] = settings
        }
        return result
    }

    public static func moveToOverlay(_ id: UUID, at requestedTime: TimeInterval, layer: Int?,
                                     in original: ProjectTimeline, sourceDurations: [UUID: TimeInterval],
                                     defaultTransition: TimeInterval, newVideoCameraMode: VideoCameraMode = .pictureInPicture,
                                     videoSourceEnd: TimeInterval? = nil,
                                     recording: RecordingOverlayInfo? = nil) throws -> ProjectTimeline {
        let map = try TimelineMap(sourceSequence: original.sourceSequence, sourceDurations: sourceDurations)
        guard let segment = map.segments.first(where: { $0.id == id }) else {
            throw VisualTrackTransferError.unsupportedClip
        }
        guard segment.media != nil || recording != nil else {
            throw VisualTrackTransferError.unsupportedClip
        }
        let overrides = original.primarySegmentAudioOverrides[id]
        var timeline = original
        let detachedAudio = DetachedAudio(overrides?.videoAudio, takingFrom: &timeline)
        timeline = try ProjectTimelineEditing.removePrimarySegment(from: timeline, segmentID: id,
            sourceDurations: sourceDurations, defaultTransitionDuration: defaultTransition)
        let remaining = map.outputDuration - segment.outputDuration
        guard segment.outputDuration <= remaining + 0.000_001 else { throw VisualTrackTransferError.insufficientMainDuration }
        let timing = OverlayTiming(startTime: min(max(requestedTime, 0), max(remaining - segment.outputDuration, 0)),
                                   duration: segment.outputDuration)
        detachedAudio?.place(in: &timeline, movingBy: timing.startTime - segment.outputStart, outputDuration: remaining)
        return try placingOnOverlay(id: id, segment: segment, timing: timing, layer: layer, in: timeline,
                                    overrides: overrides, sourceDurations: sourceDurations, newVideoCameraMode: newVideoCameraMode,
                                    videoSourceEnd: videoSourceEnd, recording: recording, copying: false)
    }

    /// A copy stays at the same output time and never ripples the programme.
    /// It starts muted to avoid doubling the same recording at playback.
    public static func copyToOverlay(_ id: UUID, copyID: UUID, in original: ProjectTimeline,
                                     sourceDurations: [UUID: TimeInterval],
                                     newVideoCameraMode: VideoCameraMode = .pictureInPicture,
                                     videoSourceEnd: TimeInterval? = nil,
                                     recording: RecordingOverlayInfo? = nil) throws -> ProjectTimeline {
        let map = try TimelineMap(sourceSequence: original.sourceSequence, sourceDurations: sourceDurations)
        guard let segment = map.segments.first(where: { $0.id == id }),
              segment.media != nil || recording != nil,
              !map.segments.contains(where: { $0.id == copyID }),
              TransferableVisualClip.find(copyID, in: original) == nil else {
            throw VisualTrackTransferError.unsupportedClip
        }
        let timing = OverlayTiming(startTime: segment.outputStart, duration: segment.outputDuration)
        var overrides = original.primarySegmentAudioOverrides[id]
        // Reattachment ownership stays with the video whose sound was detached.
        if overrides?.videoAudio?.detachedGroup != nil { overrides?.videoAudio = nil }
        return try placingOnOverlay(id: copyID, segment: segment, timing: timing, layer: nil, in: original,
                                    overrides: overrides, sourceDurations: sourceDurations, newVideoCameraMode: newVideoCameraMode,
                                    videoSourceEnd: videoSourceEnd, recording: recording, copying: true)
    }

    private static func placingOnOverlay(id: UUID, segment: ResolvedRecordingSegment, timing: OverlayTiming,
                                         layer: Int?, in source: ProjectTimeline, overrides: PrimarySegmentAudioOverrides?,
                                         sourceDurations: [UUID: TimeInterval], newVideoCameraMode: VideoCameraMode,
                                         videoSourceEnd: TimeInterval?, recording: RecordingOverlayInfo?, copying: Bool) throws -> ProjectTimeline {
        var timeline = source
        let targetLayer = layer ?? timeline.visualLayer(for: timing)
        guard let media = segment.media else {
            guard let info = recording else { throw VisualTrackTransferError.unsupportedClip }
            var volume = overrides?.systemVolume ?? 1
            if copying || overrides?.isSystemMuted == true { volume = 0 }
            var clip = VideoClip(
                id: id,
                timing: timing,
                sourcePath: info.sourcePath,
                sourceStart: segment.sourceStart,
                aspect: info.aspect,
                layerIndex: targetLayer
            )
            clip.recordingSourceID = info.sourceID
            clip.playbackRate = segment.playbackRate
            clip.sourceFileEnd = info.fileDuration
            clip.cameraMode = newVideoCameraMode
            clip.videoAudio = overrides?.videoAudio ?? info.recordingAudio
            clip.volume = volume
            clip.mainTrackStyle = MainTrackVisualStyle(usesFrameStyle: false, screenAppearance: nil, sceneStyle: segment.sceneStyle)
            clip.mediaRotation = segment.mediaRotation
            timeline.videoClips.append(clip)
            try ProjectTimelineEditing.validate(timeline, sourceDurations: sourceDurations)
            return timeline
        }

        let style = MainTrackVisualStyle(usesFrameStyle: media.usesFrameStyle,
            screenAppearance: media.screenAppearance, sceneStyle: segment.sceneStyle)
        var volume = overrides?.systemVolume ?? media.transferSound?.volume ?? 1
        if copying || overrides?.isSystemMuted == true { volume = 0 }
        let stickerOrigin: StickerClip?
        if case let .sticker(saved) = media.overlayOrigin { stickerOrigin = saved }
        else if let path = media.imagePath {
            stickerOrigin = StickerClip(id: id, timing: timing, relativePath: path, width: 1,
                cornerRadius: 0, shadowOpacity: 0, animation: .none, enterDuration: 0, exitDuration: 0, backdropBlur: 0)
        } else { stickerOrigin = nil }
        if let path = media.motionPath {
            var clip: AnimationClip
            if case let .animation(saved) = media.overlayOrigin { clip = saved }
            else { clip = AnimationClip(id: id, timing: timing, sourcePath: path, width: 1) }
            clip.id = id; clip.timing = timing; clip.sourcePath = path
            clip.timeOffset = segment.sourceStart; clip.playbackRate = segment.playbackRate
            clip.cameraSlot = media.cameraSlot
            clip.titleSceneID = media.titleSceneID
            clip.properties = media.properties; clip.elementEdits = media.elementEdits
            clip.layerIndex = targetLayer; clip.mainTrackStyle = style
            if let soundPath = media.soundPath {
                clip.soundtrack = VisualClipSound(path: soundPath, volume: volume,
                    fadeIn: media.transferSound?.fadeIn ?? 0, fadeOut: media.transferSound?.fadeOut ?? 0)
            }
            if media.titleSceneID != nil {
                if media.soundPath == nil { clip.soundtrack = nil }
                clip.soundtrack?.volume = overrides?.systemVolume ?? media.transferSound?.volume ?? 1
                clip.soundtrack?.isMuted = copying || overrides?.isSystemMuted == true ? true : nil
            } else if copying { clip.soundtrack?.volume = 0 }
            timeline.animationClips.append(clip)
        } else if var clip = stickerOrigin {
            if let path = media.imagePath { clip.relativePath = path }
            clip.id = id; clip.timing = timing; clip.layerIndex = targetLayer; clip.mainTrackStyle = style
            clip.sourceStart = segment.sourceStart; clip.playbackRate = segment.playbackRate
            timeline.stickerClips.append(clip)
        } else {
            var clip: VideoClip
            if case let .video(saved) = media.overlayOrigin { clip = saved }
            else {
                clip = VideoClip(id: id, timing: timing, sourcePath: media.path,
                                 aspect: 1 / max(media.sourceAspectRatio ?? (16.0 / 9.0), 0.001))
                clip.cameraMode = newVideoCameraMode
            }
            clip.id = id; clip.timing = timing; clip.sourcePath = media.path
            clip.sourceStart = segment.sourceStart; clip.playbackRate = segment.playbackRate
            clip.sourceFileEnd = videoSourceEnd ?? clip.sourceFileEnd ?? media.fileDuration
            clip.isFreezeFrame = media.stillRole != nil
            clip.videoAudio = overrides?.videoAudio
            clip.volume = volume; clip.layerIndex = targetLayer; clip.mainTrackStyle = style
            clip.mediaRotation = segment.mediaRotation
            timeline.videoClips.append(clip)
        }
        try ProjectTimelineEditing.validate(timeline, sourceDurations: sourceDurations)
        return timeline
    }
}
