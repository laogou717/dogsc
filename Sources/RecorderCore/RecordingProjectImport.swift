import Foundation

public struct RecordingProjectImportOptions: Equatable, Sendable {
    /// The primary recording is always selected. Additional takes may
    /// themselves come from other projects and must be explicitly requested.
    public var includesOtherRecordings = false
    public var includesMotion = true
    public var includesSubtitles = true
    public var includesOverlays = true
    public var includesAudio = true
    public var copiesMedia = true
    public init() {}
}

/// A pure edit decision. File preparation happens before this transaction;
/// replacing its result is one undo command, including all source identities.
public enum RecordingProjectImport {
    /// Add recordings and their source markers. The destination keeps its
    /// own media bin, folder structure and timeline.
    public static func adding(
        _ imported: RecorderProject, into current: RecorderProject,
        currentDurations: [UUID: TimeInterval], importedDurations: [UUID: TimeInterval],
        sourceIDs: [UUID: UUID]
    ) throws -> RecorderProject {
        var result = current
        result.stabilizeRecordingColors()
        var nextColor = (result.additionalSources.compactMap(\.colorIndex).max() ?? -1) + 1
        var durations = currentDurations
        for var source in imported.sources {
            guard let id = sourceIDs[source.id], id != RecordingSource.primaryID,
                  !result.sources.contains(where: { $0.id == id }),
                  let duration = importedDurations[source.id] else {
                throw ProjectTimelineEditingError.invalidSourceSequence
            }
            source.screenAppearance = source.screenAppearance ?? ScreenCardAppearance(canvas: imported.canvas)
            if source.capture.source == .cameraOnly && source.cameraAppearance == nil {
                source.cameraAppearance = imported.camera
            }
            source.id = id
            source.colorIndex = nextColor; nextColor += 1
            result.additionalSources.append(source)
            durations[id] = duration
        }
        result.recordingMarkers += imported.recordingMarkers.compactMap { marker in
            guard marker.insertedSourceID == nil else { return nil }
            return sourceIDs[marker.resolvedSourceID].map {
                RecordingMarker(sourceTime: marker.sourceTime, number: marker.number, sourceID: $0,
                                duration: marker.duration, name: marker.name)
            }
        }
        try ProjectTimelineEditing.validate(result.timeline, sourceDurations: durations)
        try ProjectValidator.validate(result)
        return result
    }

    public static func insertionTime(_ requested: TimeInterval, map: TimelineMap) -> TimeInterval {
        let time = min(max(requested.isFinite ? requested : map.outputDuration, 0), map.outputDuration)
        guard let segment = map.segment(atOutputTime: time) else { return map.outputDuration }
        if time - segment.outputStart < 1.0 / 60 { return segment.outputStart }
        if segment.outputEnd - time < 1.0 / 60 { return segment.outputEnd }
        return time
    }

    /// A programme inserted through an existing effect splits that effect.
    /// The right fragment resumes its original media/animation phase after
    /// the imported interval rather than stretching music or covering it.
    static func splitEdits(_ original: ProjectTimeline, at time: Double) -> ProjectTimeline {
        var t = original
        t.zoomClips = t.zoomClips.flatMap { old -> [ZoomAnimationClip] in
            guard old.startTime < time else { return [old] }
            var left = old
            left.endTime = min(old.endTime, time)
            left.exitDuration = min(old.exitDuration, max(time - left.endTime, 0))
            guard old.endTime > time else { return [left] }
            var right = old; right.id = UUID(); right.startTime = time
            let elapsed = max(time - old.startTime, 0)
            right.enterProgressOffset = continued(old.enterProgressOffset, elapsed: elapsed, duration: old.enterDuration)
            right.enterDuration = max(old.enterDuration - elapsed, 0)
            return [left, right]
        }
        let originalMotionIDs = Set(t.screenMotionClips.map(\.id) + t.cameraMotionClips.map(\.id))
        var rightGroups: [UUID: UUID] = [:]
        func splitGroup(_ group: UUID?, clipID: UUID) -> UUID? {
            guard let group, !originalMotionIDs.contains(clipID) else { return group }
            if let id = rightGroups[group] { return id }
            let id = UUID(); rightGroups[group] = id; return id
        }
        t.screenMotionClips = splitTransitions(t.screenMotionClips, timing: \.timing, id: \.id, at: time).map {
            var clip = $0; clip.groupID = splitGroup(clip.groupID, clipID: clip.id); return clip
        }
        t.cameraMotionClips = splitTransitions(t.cameraMotionClips, timing: \.timing, id: \.id, at: time).map {
            var clip = $0; clip.groupID = splitGroup(clip.groupID, clipID: clip.id); return clip
        }
        t.screenEffectClips = splitOverlays(t.screenEffectClips, timing: \.timing, id: \.id, at: time)
        t.mosaicClips = splitOverlays(t.mosaicClips, timing: \.timing, id: \.id, at: time)
        t.stickerClips = splitOverlays(t.stickerClips, timing: \.timing, id: \.id, at: time) { c, offset in
            if offset > 0 { c.enterDuration = 0 } else { c.exitDuration = 0 }
        }
        t.animationClips = splitOverlays(t.animationClips, timing: \.timing, id: \.id, at: time) { $0.timeOffset += $1 * $0.playbackRate }
        t.audioClips = splitOverlays(t.audioClips, timing: \.timing, id: \.id, at: time) { c, offset in
            c.sourceStart += offset * c.playbackRate
            if offset > 0 { c.fadeIn = 0 } else { c.fadeOut = 0 }
        }
        t.videoClips = splitVideos(t.videoClips, at: time)
        t.subtitleCues = splitOverlays(t.subtitleCues, timing: \.timing, id: \.id, at: time)
        return t
    }
    private static func continued(_ phase: Double, elapsed: Double, duration: Double) -> Double {
        duration > 0 ? min(phase + (1 - phase) * elapsed / duration, 1) : 1
    }
    private static func splitTransitions<C>(_ clips: [C], timing: WritableKeyPath<C, TransitionTiming>,
                                           id: WritableKeyPath<C, UUID>, at time: Double) -> [C] {
        clips.flatMap { old -> [C] in
            let before = old[keyPath: timing]
            guard before.startTime < time else { return [old] }
            var left = old
            left[keyPath: timing].duration = min(before.duration, time - before.startTime)
            left[keyPath: timing].returnDuration = min(before.returnDuration, max(time - left[keyPath: timing].endTime, 0))
            guard before.endTime > time else { return [left] }
            var right = old; right[keyPath: id] = UUID()
            var after = before
            after.startTime = time; after.duration = before.endTime - time
            after.leadInProgressOffset = continued(before.leadInProgressOffset, elapsed: time - before.startTime, duration: before.leadInDuration)
            after.leadInDuration = max(before.leadInDuration - (time - before.startTime), 0)
            right[keyPath: timing] = after
            return [left, right]
        }
    }
    static func splitVideos(_ clips: [VideoClip], at time: Double) -> [VideoClip] {
        splitOverlays(clips, timing: \.timing, id: \.id, at: time) { clip, elapsed in
            clip.sourceStart += elapsed * clip.playbackRate
        }
    }

    private static func splitOverlays<C>(_ clips: [C], timing: WritableKeyPath<C, OverlayTiming>,
                                        id: WritableKeyPath<C, UUID>, at time: Double,
                                        adjusting: (inout C, Double) -> Void = { _, _ in }) -> [C] {
        clips.flatMap { old -> [C] in
            let before = old[keyPath: timing]
            let cutTolerance: Double = 0.002
            guard before.startTime + cutTolerance < time, before.endTime - cutTolerance > time else { return [old] }
            var left = old; left[keyPath: timing].duration = time - before.startTime; adjusting(&left, 0)
            var right = old; right[keyPath: id] = UUID()
            right[keyPath: timing] = OverlayTiming(startTime: time, duration: before.endTime - time)
            adjusting(&right, time - before.startTime)
            return [left, right]
        }
    }
}
