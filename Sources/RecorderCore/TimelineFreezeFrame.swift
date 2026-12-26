import Foundation

public extension ProjectTimelineEditing {
    /// A hold has a virtual trim range, but always decodes its silent still movie at zero.
    static func freezePrimary(in timeline: ProjectTimeline, segmentID: UUID, at time: Double,
                              still: InsertedMedia, duration: Double, id: UUID,
                              sourceDurations: [UUID: Double]) throws -> ProjectTimeline {
        let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: sourceDurations)
        let boundaryTolerance: TimeInterval = 0.002
        guard time.isFinite, still.stillRole == .freeze else {
            throw ProjectTimelineEditingError.splitOutsideSegment
        }
        let resolvedTime: TimeInterval
        if let source = map.segment(atOutputTime: time), source.id == segmentID {
            resolvedTime = time
        } else if let last = map.segments.last, last.id == segmentID,
                  abs(time - map.outputDuration) <= boundaryTolerance {
            resolvedTime = map.outputDuration
        } else {
            throw ProjectTimelineEditingError.splitOutsideSegment
        }
        return try insertPrimarySegments(in: timeline,
            segments: [RecordingSegment(id: id, sourceStart: 0, sourceDuration: duration, media: still)],
            atOutputTime: resolvedTime, sourceDurations: sourceDurations, snapsToBoundaries: false)
    }

    static func freezeOverlay(in original: ProjectTimeline, clipID: UUID, at time: Double,
                              still: InsertedMedia, duration: Double, id: UUID,
                              tail: InsertedMedia, sourceDurations: [UUID: Double]) throws -> ProjectTimeline {
        let boundaryTolerance: TimeInterval = 0.002
        guard let video = original.videoClips.first(where: { $0.id == clipID }),
              time >= video.timing.startTime - boundaryTolerance,
              time <= video.timing.endTime + boundaryTolerance,
              duration.isFinite, duration > 0, still.stillRole == .freeze else {
            throw ProjectTimelineEditingError.splitOutsideSegment
        }
        let clampedTime: Double
        if time <= video.timing.startTime + boundaryTolerance {
            clampedTime = video.timing.startTime
        } else if time >= video.timing.endTime - boundaryTolerance {
            clampedTime = video.timing.endTime
        } else {
            clampedTime = time
        }
        var timeline = original
        timeline.videoClips.removeAll { $0.id == clipID }
        timeline.videoClips += RecordingProjectImport.splitVideos([video], at: clampedTime)
        shiftVisualLane(in: &timeline, layer: video.layerIndex, from: clampedTime, by: duration)
        var hold = video
        hold.id = id
        hold.timing = OverlayTiming(startTime: clampedTime, duration: duration)
        hold.isFreezeFrame = true
        hold.sourcePath = still.path
        hold.sourceFileEnd = still.fileDuration
        hold.sourceStart = 0
        hold.playbackRate = 1
        hold.videoAudio = nil
        hold.volume = 0
        timeline.videoClips.append(hold)
        try fitOverlayTail(in: &timeline, tail: tail, sourceDurations: sourceDurations)
        try validate(timeline, sourceDurations: sourceDurations)
        return timeline
    }

    static func resizeOverlayFreeze(in original: ProjectTimeline, id: UUID, duration: Double,
                                    tail: InsertedMedia, sourceDurations: [UUID: Double]) throws -> ProjectTimeline {
        guard duration.isFinite, duration > 0,
              let index = original.videoClips.firstIndex(where: { $0.id == id && $0.isFreezeFrame }) else {
            throw ProjectTimelineEditingError.trimOutsideSegment(id)
        }
        let hold = original.videoClips[index]
        var timeline = original
        shiftVisualLane(in: &timeline, layer: hold.layerIndex, from: hold.timing.endTime,
                        by: duration - hold.timing.duration)
        timeline.videoClips[index].timing.duration = duration
        try fitOverlayTail(in: &timeline, tail: tail, sourceDurations: sourceDurations)
        return timeline
    }

    private static func shiftVisualLane(in timeline: inout ProjectTimeline, layer: Int, from time: Double, by delta: Double) {
        func shifted<C: TimedOverlayClip>(_ clips: [C], layerOf: (C) -> Int) -> [C] {
            clips.map { original in
                var clip = original
                if layerOf(clip) == layer, clip.timing.startTime >= time - 1e-9 {
                    clip.timing.startTime += delta
                }
                return clip
            }
        }
        timeline.videoClips = shifted(timeline.videoClips, layerOf: \.layerIndex)
        timeline.animationClips = shifted(timeline.animationClips, layerOf: \.layerIndex)
        timeline.stickerClips = shifted(timeline.stickerClips, layerOf: \.layerIndex)
    }

    /// The main track owns the programme clock. Extend it only when an overlay
    /// would otherwise run past its end, without delaying any existing main footage.
    private static func fitOverlayTail(in timeline: inout ProjectTimeline, tail: InsertedMedia,
                                       sourceDurations: [UUID: Double]) throws {
        let map = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: sourceDurations)
        let previous = map.segments.last.flatMap { $0.media?.stillRole == .overlayTail ? $0 : nil }
        let base = previous?.outputStart ?? map.outputDuration
        let visualEnd = [timeline.videoClips.map(\.timing.endTime).max(), timeline.stickerClips.map(\.timing.endTime).max(),
                         timeline.animationClips.map(\.timing.endTime).max()].compactMap { $0 }.max() ?? 0
        guard visualEnd > base || previous != nil else { return }
        let end = [visualEnd, timeline.audioClips.map(\.timing.endTime).max(),
                   timeline.subtitleCues.map(\.timing.endTime).max(), timeline.zoomClips.map(\.endTime).max(),
                   timeline.screenMotionClips.map(\.timing.effectEndTime).max(), timeline.cameraMotionClips.map(\.timing.effectEndTime).max(),
                   timeline.screenEffectClips.map(\.timing.endTime).max(),
                   timeline.mosaicClips.map(\.timing.endTime).max()].compactMap { $0 }.max() ?? base
        var segments = map.segments.map(authoredSegment)
        if let previous {
            segments.removeLast()
            if end <= base { timeline.primarySegmentAudioOverrides.removeValue(forKey: previous.id) }
        }
        if end > base {
            segments.append(RecordingSegment(id: previous?.id ?? UUID(), sourceStart: 0, sourceDuration: end - base, media: tail))
        }
        timeline.sourceSequence = .edited(segments)
    }
}
