import AVFoundation
import Foundation
import OSLog
import RecorderCore

/// Quantize absolute cut points once. Independent rounding of start and
/// duration can put a one-tick hole between otherwise contiguous edits.
/// Volume automation must use these same boundaries, including at 20x.
private func compositionBoundary(_ seconds: Double) -> CMTime {
    let scale: CMTimeScale = 60_000
    guard let ticks = Int64(exactly: (seconds * Double(scale)).rounded()) else { return .invalid }
    return CMTime(value: ticks, timescale: scale)
}

extension TimelineMediaSlice {
    /// AVPlayerItemVideoOutput reports a time on the composition clock. At a
    /// fractional cut the first sample can precede the authored Double by up
    /// to half a tick. Do not reject it or assign it to the preceding slice.
    func containsCompositionTime(_ time: CMTime) -> Bool {
        time.isNumeric && time >= compositionBoundary(outputStart) && time < compositionBoundary(outputEnd)
    }
}

enum TimelineCompositionError: LocalizedError, Equatable {
    case emptyPrimaryPlan
    case cannotCreateTrack(String)
    case invalidSlice(role: String, segmentID: UUID)
    case sliceOutsideSource(role: String, segmentID: UUID)
    case insertionFailed(role: String, segmentID: UUID, reason: String)

    var errorDescription: String? {
        switch self {
        case .emptyPrimaryPlan:
            return appLocalized("剪辑后的主录屏时间线为空，无法预览或导出。")
        case let .cannotCreateTrack(role):
            return String(format: appLocalized("无法为%@创建剪辑合成轨。"), appLocalized(role))
        case let .invalidSlice(role, _):
            return String(format: appLocalized("%@片段的时间范围无效，无法准备预览。"), appLocalized(role))
        case let .sliceOutsideSource(role, _):
            return String(format: appLocalized("%@片段超出素材可用范围，请重新调整或还原该片段。"), appLocalized(role))
        case let .insertionFailed(role, _, _):
            return String(format: appLocalized("无法合成%@片段。请确认项目素材仍然可读，然后重新打开项目。"), appLocalized(role))
        }
    }
}

/// One fader per role. Keep normal speech off the time-pitch processor so
/// a fast or slow interval cannot delay the normal samples after it.
struct TimelineRecordingAudio {
    enum Role { case system, microphone }
    let role: Role
    let retimed: Bool
    let track: AVMutableCompositionTrack
    let segmentIndices: [Int]
}

/// Immutable AVFoundation media prepared from `ProjectTimelineMediaPlan`.
/// Both preview and export read these same output-clock compositions.
struct TimelineCompositionBundle {
    let plan: ProjectTimelineMediaPlan
    let primaryComposition: AVMutableComposition
    let primaryVideoTrack: AVMutableCompositionTrack
    let primaryVideoTracks: [AVMutableCompositionTrack]
    let primaryVideoComposition: AVVideoComposition?
    let recordingAudio: [TimelineRecordingAudio]
    let cameraComposition: AVMutableComposition?
    let cameraVideoTrack: AVMutableCompositionTrack?
    /// EDT-054: music and sound effects mixed into the primary composition.
    var externalAudio: [TimelineExternalAudioTrack] = []
    var interactionSource: InteractionSoundTrack?
    var interactionTracks: [InteractionSoundTrack.Input] = []
    var recordingSources: [UUID: TimelineRecordingSourceTracks] = [:]
    var insertedSources: [String: LoadedTimelineTrack] = [:]

    var hasSystemAudio: Bool { recordingAudio.contains { $0.role == .system } }
    var hasMicrophoneAudio: Bool { recordingAudio.contains { $0.role == .microphone } }
    var recordingAudioTracks: [AVMutableCompositionTrack] { recordingAudio.map(\.track) }

    var speechAudioTracks: [AVMutableCompositionTrack] {
        recordingAudioTracks + externalAudio.filter { $0.clip.kind == .voiceover || $0.clip.videoOrigin?.isRecordingSound == true }.map(\.track)
    }

    /// The reader must receive every mix input. Audio-mix parameters alone
    /// cannot include music, motion sounds or imported video audio in its output.
    var mixedAudioTracks: [AVMutableCompositionTrack] {
        recordingAudioTracks + externalAudio.map(\.track) + interactionTracks.map(\.track)
    }

    /// Main-track inserts use the same per-segment volume/undo data as a
    /// recording, and external audio/video overlay clips can also update their
    /// gain/mute/fades/ducking at mix time without rebuilding compositions.
    func externalAudioWithSegmentVolumes(
        _ overrides: [UUID: PrimarySegmentAudioOverrides],
        externalClips: [AudioClip]? = nil,
        speech: [OverlayTiming]? = nil
    ) -> [TimelineExternalAudioTrack] {
        let insertedIDs = Set(plan.primary.slices.filter { $0.media != nil }.map(\.segmentID))
        let liveClipsByID: [UUID: AudioClip]? = externalClips.map { clips in
            clips.reduce(into: [:]) { $0[$1.id] = $1 }
        }
        return externalAudio.map { external in
            if insertedIDs.contains(external.clip.id) {
                guard let value = overrides[external.clip.id] else { return external }
                var clip = external.clip
                clip.volume = value.isSystemMuted == true ? 0 : (value.systemVolume ?? clip.volume)
                clip.isMuted = value.videoAudio != nil || value.isSystemMuted == true
                return TimelineExternalAudioTrack(track: external.track, clip: clip, speech: external.speech)
            }
            guard let liveClipsByID else { return external }
            var clip = external.clip
            if let live = liveClipsByID[clip.id] {
                clip.volume = live.volume
                clip.isMuted = live.isMuted
                clip.fadeIn = live.fadeIn
                clip.fadeOut = live.fadeOut
                clip.ducksUnderSpeech = live.ducksUnderSpeech
                clip.kind = live.kind
            }
            return TimelineExternalAudioTrack(
                track: external.track,
                clip: clip,
                speech: speech ?? external.speech
            )
        }
    }

    func primarySegmentAudioMixRanges(
        audio: AudioStyle,
        overrides: [UUID: PrimarySegmentAudioOverrides]
    ) -> [TimelineSegmentAudioMixRange] {
        plan.timelineMap.segments.map { segment in
            let segmentOverrides = overrides[segment.id]
                ?? PrimarySegmentAudioOverrides()
            let systemIsMuted = segmentOverrides.isSystemMuted
                ?? audio.isSystemMuted
            let microphoneIsMuted = segmentOverrides.isMicrophoneMuted
                ?? audio.isMicrophoneMuted
            let systemVolume = systemIsMuted || segmentOverrides.videoAudio != nil
                ? 0
                : min(max(segmentOverrides.systemVolume ?? audio.systemVolume, 0), 1)
            let microphoneVolume = microphoneIsMuted || segmentOverrides.videoAudio != nil
                ? 0
                : min(max(segmentOverrides.microphoneVolume ?? audio.microphoneVolume, 0), 1)
            return TimelineSegmentAudioMixRange(
                range: CMTimeRange(
                    start: compositionBoundary(segment.outputStart),
                    end: compositionBoundary(segment.outputEnd)
                ),
                systemTrackVolume: Float(systemVolume),
                microphoneTrackVolume: Float(microphoneVolume)
            )
        }
    }

    func resolvedAudioMix(
        audio: AudioStyle,
        overrides: [UUID: PrimarySegmentAudioOverrides],
        externalClips: [AudioClip]? = nil,
        speech: [OverlayTiming]? = nil,
        includeExternalAudio: Bool = true,
        timePitchAlgorithm: AVAudioTimePitchAlgorithm = .spectral,
        masterGain: Float = 1
    ) -> AVAudioMix? {
        resolvedAudioMix(audio: audio, ranges: primarySegmentAudioMixRanges(audio: audio, overrides: overrides),
            external: externalAudioWithSegmentVolumes(overrides, externalClips: externalClips, speech: speech),
            includeExternalAudio: includeExternalAudio, timePitchAlgorithm: timePitchAlgorithm, masterGain: masterGain)
    }

    /// Use the exact same resolved faders for headroom and playback, including
    /// per-cut recording gain and the live levels of detached audio.
    func resolvedAudioMix(
        audio: AudioStyle, ranges: [TimelineSegmentAudioMixRange], external: [TimelineExternalAudioTrack],
        includeExternalAudio: Bool, timePitchAlgorithm: AVAudioTimePitchAlgorithm, masterGain: Float
    ) -> AVAudioMix? {
        let baseMicVolume = audio.isMicrophoneMuted
            ? 0
            : Float(min(max(audio.microphoneVolume, 0), 1))
        let baseSysVolume = audio.isSystemMuted
            ? 0
            : Float(min(max(audio.systemVolume, 0), 1))
        return TimelineCompositionBuilder.audioMix(
            recordingAudio: recordingAudio,
            systemVolume: baseSysVolume * masterGain,
            primarySegmentRanges: ranges.map {
                TimelineSegmentAudioMixRange(range: $0.range,
                    systemTrackVolume: $0.systemTrackVolume * masterGain,
                    microphoneTrackVolume: $0.microphoneTrackVolume * masterGain)
            },
            externalAudio: external
                .filter { includeExternalAudio || $0.clip.kind == .voiceover || $0.clip.videoOrigin?.isRecordingSound == true },
            interactions: includeExternalAudio ? interactionTracks.map { ($0.track, Float($0.channel.volume(in: audio.soundMix))) } : [],
            microphoneVolume: baseMicVolume * masterGain,
            timePitchAlgorithm: timePitchAlgorithm, masterGain: masterGain
        )
    }

}

struct TimelineSegmentAudioMixRange: Equatable, Sendable {
    let range: CMTimeRange
    var systemTrackVolume: Float
    let microphoneTrackVolume: Float
}

struct TimelineCameraComposition {
    let composition: AVMutableComposition
    let track: AVMutableCompositionTrack
}

extension InsertedMedia {
    /// Playback and the timeline waveform must choose the same sound after
    /// moving a video or HTML animation between tracks.
    var ownAudioPath: String? {
        guard hasEmbeddedAudio else { return nil }
        return transferSound?.path ?? soundPath ?? path
    }
}

enum TimelineCompositionBuilder {
    private static let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "timeline-composition"
    )

    static func build(
        plan: ProjectTimelineMediaPlan,
        sources: [UUID: TimelineRecordingSourceTracks],
        audioClips: [AudioClip] = [],
        speech: [OverlayTiming] = [],
        insertedVideo: [String: LoadedTimelineTrack] = [:],
        externalAudioTracks: [String: LoadedTimelineTrack] = [:],
        interactionSound: InteractionSoundTrack? = nil,
        includeCameraComposition: Bool = true
    ) throws -> TimelineCompositionBundle {
        guard plan.outputDuration.isFinite, plan.outputDuration > 0, !plan.primary.slices.isEmpty else {
            throw TimelineCompositionError.emptyPrimaryPlan
        }
        let primaryComposition = AVMutableComposition()
        let primaryVideoTrack = try insert(
            slices: plan.primary.slices, sources: sources.mapValues(\.screen),
            sourceTimeOffsets: plan.sourceTimeOffsets, mediaType: .video, role: "主轨画面",
            into: primaryComposition, inserted: insertedVideo)
        let segments = plan.timelineMap.segments
        let indices = Dictionary(uniqueKeysWithValues: segments.enumerated().map { ($0.element.id, $0.offset) })
        struct RecordingLane {
            var slices: [TimelineMediaSlice] = []
            var cuts: [Int] = []
            var end: TimeInterval = 0
        }
        func audioTracks(_ plan: TimelineMediaPlan?, sources: [UUID: LoadedTimelineTrack],
                         role: TimelineRecordingAudio.Role) throws -> [TimelineRecordingAudio] {
            guard let plan, !sources.isEmpty else { return [] }
            // AVFoundation smooths faders at adjacent edits. Keep gain changes
            // in the gaps between clips on the same lane. Two lanes suffice
            // for ordinary cuts. Reserve up to four for single-frame edits at
            // 60 fps without opening a new decoder for every cut.
            var tracks: [TimelineRecordingAudio] = []
            for retimed in [false, true] {
                var lanes: [RecordingLane] = []
                for slice in plan.slices where sources[slice.sourceID] != nil &&
                    (abs(slice.sourceTimeScale - 1) > 0.000_001) == retimed {
                    guard let cut = indices[slice.segmentID] else {
                        throw TimelineCompositionError.invalidSlice(role: role == .system ? "系统声音" : "麦克风",
                                                                    segmentID: slice.segmentID)
                    }
                    let segment = segments[cut]
                    let slot: Int
                    if let ready = lanes.firstIndex(where: {
                        $0.cuts.last == cut || segment.outputStart - $0.end >= 0.05 - 0.000_001
                    }) {
                        slot = ready
                    } else if lanes.count < 4 {
                        slot = lanes.count
                        lanes.append(RecordingLane())
                    } else {
                        slot = lanes.indices.min(by: { lanes[$0].end < lanes[$1].end }) ?? 0
                    }
                    lanes[slot].slices.append(slice)
                    if lanes[slot].cuts.last != cut { lanes[slot].cuts.append(cut) }
                    lanes[slot].end = segment.outputEnd
                }
                for lane in lanes {
                    let track = try insert(slices: lane.slices, sources: sources, sourceTimeOffsets: [:], mediaType: .audio,
                        role: role == .system ? "系统声音" : "麦克风", into: primaryComposition)
                    tracks.append(TimelineRecordingAudio(role: role, retimed: retimed, track: track, segmentIndices: lane.cuts))
                }
            }
            return tracks
        }
        let system = try audioTracks(plan.systemAudio, sources: sources.compactMapValues(\.systemAudio), role: .system)
        let microphones = try audioTracks(plan.microphone, sources: sources.compactMapValues(\.microphone), role: .microphone)
        let camera = includeCameraComposition
            ? try buildCamera(plan: plan.camera, sources: sources.compactMapValues(\.camera))
            : nil
        let clips = audioClips + insertedAudioClips(plan.primary)
        let externalAudio = insertExternalAudio(
            clips,
            into: primaryComposition,
            outputDuration: plan.outputDuration,
            loadedAudio: externalAudioTracks
        ).map { track -> TimelineExternalAudioTrack in var track = track; track.speech = speech; return track }
        var bundle = TimelineCompositionBundle(
            plan: plan, primaryComposition: primaryComposition, primaryVideoTrack: primaryVideoTrack,
            primaryVideoTracks: [primaryVideoTrack], primaryVideoComposition: nil,
            recordingAudio: system + microphones,
            cameraComposition: camera?.composition, cameraVideoTrack: camera?.track)
        bundle.externalAudio = externalAudio
        bundle.interactionSource = interactionSound
        bundle.interactionTracks = try interactionSound?.insert(into: primaryComposition) ?? []
        bundle.recordingSources = sources
        bundle.insertedSources = insertedVideo
        return bundle
    }

    /// Inserts each music/effect clip as its own audio track at its output
    /// time. Missing or unreadable files are skipped, never fatal.
    /// The sound of main-track inserted videos, placed like audio clips.
    static func insertedAudioClips(_ plan: TimelineMediaPlan) -> [AudioClip] {
        plan.slices.compactMap { slice in
            guard let media = slice.media, let path = media.ownAudioPath else { return nil }
            // A live HTML motion's sound is its own file beside the stand-in.
            var clip = AudioClip(
                id: slice.segmentID,
                timing: OverlayTiming(startTime: slice.outputStart, duration: slice.duration),
                sourcePath: path,
                sourceStart: slice.sourceStart,
                volume: media.transferSound?.volume ?? 1, fadeIn: media.transferSound?.fadeIn ?? 0,
                fadeOut: media.transferSound?.fadeOut ?? 0, kind: .effect, playbackRate: slice.sourceTimeScale)
            clip.ducksUnderSpeech = false
            return clip
        }
    }

    /// Loads the video track of every file inserted on the main track.
    static func loadInsertedVideo(for plan: TimelineMediaPlan) async -> [String: LoadedTimelineTrack] {
        var result: [String: LoadedTimelineTrack] = [:]
        for path in Set(plan.slices.compactMap { $0.media?.path }) {
            let url = ProjectFiles.url(path)
            guard FileManager.default.fileExists(atPath: url.path),
                  let loaded = try? await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .video, role: "插入视频") else { continue }
            result[path] = loaded
        }
        return result
    }

    /// Loads the audio track of every external audio/music/effect clip asynchronously.
    static func loadExternalAudio(for clips: [AudioClip]) async -> [String: LoadedTimelineTrack] {
        var result: [String: LoadedTimelineTrack] = [:]
        for path in Set(clips.map(\.sourcePath)) {
            let url = ProjectFiles.url(path)
            guard FileManager.default.fileExists(atPath: url.path),
                  let loaded = try? await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .audio, role: "音频") else { continue }
            result[path] = loaded
        }
        return result
    }

    static func insertExternalAudio(
        _ clips: [AudioClip],
        into composition: AVMutableComposition,
        outputDuration: TimeInterval
    ) async -> [TimelineExternalAudioTrack] {
        let loaded = await loadExternalAudio(for: clips)
        return insertExternalAudio(clips, into: composition, outputDuration: outputDuration, loadedAudio: loaded)
    }

    static func insertExternalAudio(
        _ clips: [AudioClip],
        into composition: AVMutableComposition,
        outputDuration: TimeInterval,
        loadedAudio: [String: LoadedTimelineTrack]
    ) -> [TimelineExternalAudioTrack] {
        clips.compactMap { clip in
            guard let loaded = loadedAudio[clip.sourcePath],
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return nil }
            let source = loaded.track
            let available = loaded.timeRange
            guard clip.playbackRate.isFinite, clip.playbackRate > 0 else { return nil }
            let start = CMTime(seconds: clip.sourceStart, preferredTimescale: 48_000) + available.start
            let length = min(clip.timing.duration, max(outputDuration - clip.timing.startTime, 0),
                             max(available.end.seconds - start.seconds, 0) / clip.playbackRate)
            guard length >= 1 / 48_000.0 else { return nil }
            do {
                try track.insertTimeRange(
                    CMTimeRange(start: start, duration: CMTime(seconds: length * clip.playbackRate, preferredTimescale: 48_000)),
                    of: source,
                    at: CMTime(seconds: clip.timing.startTime, preferredTimescale: 48_000)
                )
                if abs(clip.playbackRate - 1) > 0.000_001 {
                    track.scaleTimeRange(CMTimeRange(start: CMTime(seconds: clip.timing.startTime, preferredTimescale: 48_000),
                        duration: CMTime(seconds: length * clip.playbackRate, preferredTimescale: 48_000)),
                        toDuration: CMTime(seconds: length, preferredTimescale: 48_000))
                }
            } catch { return nil }
            return TimelineExternalAudioTrack(track: track, clip: clip, sourceEnd: available.end.seconds)
        }
    }

    static func buildCamera(plan: TimelineMediaPlan?, sources: [UUID: LoadedTimelineTrack]) throws -> TimelineCameraComposition? {
        guard let plan, !plan.slices.isEmpty, !sources.isEmpty else { return nil }
        let composition = AVMutableComposition()
        let track = try insert(slices: plan.slices, sources: sources, sourceTimeOffsets: [:], mediaType: .video,
            role: "摄像头", into: composition, allowsMissingSources: true)
        return TimelineCameraComposition(composition: composition, track: track)
    }

    static func audioMix(
        recordingAudio: [TimelineRecordingAudio],
        systemVolume: Float,
        primarySegmentRanges: [TimelineSegmentAudioMixRange] = [],
        externalAudio: [TimelineExternalAudioTrack] = [],
        interactions: [(track: AVCompositionTrack, volume: Float)] = [],
        microphoneVolume: Float,
        timePitchAlgorithm: AVAudioTimePitchAlgorithm = .spectral,
        masterGain: Float = 1
    ) -> AVAudioMix? {
        // AVAudioMix accepts one parameter object per physical track. Write
        // each clip's independent envelope in chronological order on shared tracks.
        var parameters: [AVAudioMixInputParameters] = []
        for (interactionTrack, interactionVolume) in interactions {
            let input = AVMutableAudioMixInputParameters(track: interactionTrack)
            input.setVolume(interactionVolume * masterGain, at: .zero)
            parameters.append(input)
        }
        var groups = Dictionary(grouping: externalAudio, by: { $0.track.trackID })
        for item in externalAudio {
            guard let clips = groups.removeValue(forKey: item.track.trackID) else { continue }
            let input = AVMutableAudioMixInputParameters(track: item.track)
            var previousEnd = 0.0
            for part in clips.sorted(by: { $0.clip.timing.startTime < $1.clip.timing.startTime }) {
                // Set the next gain during silence so a processing block that
                // straddles the cut already has the new level at the first sample.
                let lead = clips.count > 1 ? (previousEnd + part.clip.timing.startTime) / 2 : nil
                part.applyMix(to: input, lead: lead, masterGain: masterGain, timePitchAlgorithm: timePitchAlgorithm)
                previousEnd = part.clip.timing.endTime
            }
            parameters.append(input)
        }
        for lane in recordingAudio {
            let mic = lane.role == .microphone
            let spans: [TimelineAudioEnvelope.Span] = lane.segmentIndices.compactMap { index in
                guard primarySegmentRanges.indices.contains(index) else { return nil }
                let range = primarySegmentRanges[index]
                return .init(range: range.range, gain: mic ? range.microphoneTrackVolume : range.systemTrackVolume)
            }
            let input = TimelineAudioEnvelope.parameters(track: lane.track,
                defaultGain: mic ? microphoneVolume : systemVolume, spans: spans)
            if lane.retimed { input.audioTimePitchAlgorithm = timePitchAlgorithm }
            parameters.append(input)
        }
        guard !parameters.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        return mix
    }

    private static func insert(
        slices: [TimelineMediaSlice],
        sources: [UUID: LoadedTimelineTrack],
        sourceTimeOffsets: [UUID: TimeInterval],
        mediaType: AVMediaType,
        role: String,
        into composition: AVMutableComposition,
        inserted: [String: LoadedTimelineTrack] = [:],
        allowsMissingSources: Bool = false
    ) throws -> AVMutableCompositionTrack {
        guard let destination = composition.addMutableTrack(withMediaType: mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw TimelineCompositionError.cannotCreateTrack(role)
        }
        // Preserve the legacy one-source transform for native preview clients.
        // Multi-source consumers orient each decoded frame with its own slice.
        if mediaType == .video, sources.count == 1, inserted.isEmpty {
            destination.preferredTransform = sources.values.first?.preferredTransform ?? .identity
        }
        let epsilon = 1.0 / 120_000.0
        for slice in slices {
            let outputStart = compositionBoundary(slice.outputStart)
            let outputEnd = compositionBoundary(slice.outputEnd)
            guard outputStart.isNumeric, outputEnd.isNumeric,
                  slice.outputStart >= 0, slice.duration > 0 else {
                throw TimelineCompositionError.invalidSlice(role: role, segmentID: slice.segmentID)
            }
            let target = CMTimeRange(start: outputStart, end: outputEnd)
            guard !target.isEmpty else { continue }
            let loaded: LoadedTimelineTrack?
            let offset: TimeInterval
            if let media = slice.media {
                loaded = inserted[media.path]
                offset = loaded?.timeRange.start.seconds ?? 0
            } else {
                loaded = sources[slice.sourceID]
                offset = sourceTimeOffsets[slice.sourceID] ?? 0
            }
            guard let loaded else {
                if slice.media != nil {
                    destination.insertEmptyTimeRange(target)
                    continue
                }
                if allowsMissingSources { continue }
                throw TimelineCompositionError.invalidSlice(role: role, segmentID: slice.segmentID)
            }
            let actualSourceStart = offset + (slice.media?.stillRole != nil ? 0 : slice.sourceStart)
            let sourceDuration = slice.media == nil ? slice.duration * slice.sourceTimeScale
                : min(slice.duration * slice.sourceTimeScale, max(loaded.timeRange.end.seconds - actualSourceStart, 0))
            if sourceDuration <= 0, slice.media != nil {
                destination.insertEmptyTimeRange(target)
                continue
            }
            let actualSourceEnd = actualSourceStart + sourceDuration
            guard actualSourceStart.isFinite, actualSourceEnd.isFinite else {
                throw TimelineCompositionError.invalidSlice(role: role, segmentID: slice.segmentID)
            }
            guard actualSourceStart >= loaded.timeRange.start.seconds - epsilon,
                  actualSourceEnd <= loaded.timeRange.end.seconds + epsilon else {
                throw TimelineCompositionError.sliceOutsideSource(role: role, segmentID: slice.segmentID)
            }
            // Leave 1x samples at 1x. A one-tick duration rounding difference
            // should never engage time-pitch processing on a normal cut.
            let sourceLength = slice.sourceTimeScale == 1 && sourceDuration == slice.duration
                ? target.duration : compositionBoundary(sourceDuration)
            let rawSourceRange = CMTimeRange(start: compositionBoundary(actualSourceStart), duration: sourceLength)
            let sourceRange = rawSourceRange.intersection(loaded.timeRange)
            guard !sourceRange.isEmpty, sourceRange.duration.value > 0 else {
                // Degenerate sub-tick sliver (< 1/60_000 s) cannot be inserted
                // into AVMutableComposition; skip rather than failing preview.
                continue
            }
            do {
                try destination.insertTimeRange(sourceRange, of: loaded.track, at: outputStart)
                if sourceRange.duration != target.duration {
                    destination.scaleTimeRange(CMTimeRange(start: outputStart, duration: sourceRange.duration),
                        toDuration: target.duration)
                }
            } catch {
                throw TimelineCompositionError.insertionFailed(role: role, segmentID: slice.segmentID, reason: error.localizedDescription)
            }
        }
        return destination
    }

}

enum TimelinePreviewMediaError: LocalizedError {
    case missingPrimaryRecording
    /// An imported recording must name itself: blaming the primary recording
    /// sends the user to a file that is perfectly healthy.
    case missingImportedRecording(name: String)
    case missingDeclaredMedia(String)
    case missingImportedDeclaredMedia(name: String, role: String)
    case missingTrack(String)
    case invalidTrackRange(String)

    var errorDescription: String? {
        switch self {
        case .missingPrimaryRecording:
            return appLocalized("找不到主录屏素材，无法构建剪辑预览。")
        case let .missingImportedRecording(name):
            return String(format: appLocalized("找不到录制「%@」的屏幕素材，无法构建剪辑预览。"), name)
        case let .missingDeclaredMedia(role):
            return String(format: appLocalized("项目声明包含%@，但素材文件不可用。"), appLocalized(role))
        case let .missingImportedDeclaredMedia(name, role):
            return String(format: appLocalized("录制「%@」声明包含%@，但素材文件不可用。"), name, appLocalized(role))
        case let .missingTrack(role):
            return String(format: appLocalized("%@素材中没有可用轨道。"), appLocalized(role))
        case let .invalidTrackRange(role):
            return String(format: appLocalized("%@素材的时间范围无效。"), appLocalized(role))
        }
    }

    /// Re-attributes a failure raised while loading an imported recording,
    /// which the shared loader can only report as the primary recording.
    func attributed(to name: String) -> TimelinePreviewMediaError {
        switch self {
        case .missingPrimaryRecording:
            return .missingImportedRecording(name: name)
        case let .missingDeclaredMedia(role):
            return .missingImportedDeclaredMedia(name: name, role: role)
        default:
            return self
        }
    }
}

struct LoadedTimelineTrack {
    /// Keep the source alive for as long as its track is used. Returning only
    /// the track from an async loader can make later composition insertion
    /// fail with AVFoundation -11800 / OSStatus -12780.
    let asset: AVURLAsset
    let track: AVAssetTrack
    let timeRange: CMTimeRange
    let preferredTransform: CGAffineTransform
    let displaySize: CGSize?
}

/// Original assets and tracks stay alive across cut-only composition rebuilds.
/// This cache belongs to the editor payload, never to a global URL-only cache.
struct TimelineRecordingSourceTracks {
    let screen: LoadedTimelineTrack
    let systemAudio: LoadedTimelineTrack?
    let camera: LoadedTimelineTrack?
    let microphone: LoadedTimelineTrack?
    let cameraContentCrop: NormalizedCrop?
    let pointerEvents: [PointerEventRecord]
    var cameraClockTransition: TimeInterval? = nil

    var usesCameraAsPrimary: Bool { camera?.track === screen.track }
}

extension TimelineMediaSlice {
    func sharesCameraFrame(with camera: TimelineMediaSlice?, at time: TimeInterval, sourceOffset: TimeInterval) -> Bool {
        guard media == nil, let camera, sourceID == camera.sourceID,
              let primaryTime = sourceTime(atOutputTime: time),
              let cameraTime = camera.sourceTime(atOutputTime: time) else { return false }
        return abs(primaryTime + sourceOffset - cameraTime) < 0.000_001
    }
}

struct TimelinePreparedSourceTracks {
    let recordings: [UUID: TimelineRecordingSourceTracks]
    // The same sources survive trims. Check once off the UI thread, so the
    // inspector can distinguish a cut from a recording without any markers.
    let recordedKeyboardActivity: Bool
    var inserted: [String: LoadedTimelineTrack] = [:]
    var externalAudio: [String: LoadedTimelineTrack] = [:]
    var interactionSound: InteractionSoundTrack?
}

let performanceLog = Logger(subsystem: "cn.laogou.dogsc", category: "performance")

enum TimelinePreviewCompositionLoader {
    static func rebuild(request: EditorMediaRequest, reusing previous: EditorPreparedMediaPayload,
                        isolation: isolated (any Actor)? = #isolation) async throws -> EditorPreparedMediaPayload? {
        var tracks = previous.sourceTracks
        let referenced = referencedSourceIDs(request.sourceSequence)
        guard referenced.isSubset(of: Set(tracks.recordings.keys)) else { return nil }
        var plan = try mediaPlan(request: request, recordings: tracks.recordings)
        plan.recordingMatches = try await RecordingMatch.regions(for: request, plan: plan)
        guard Set(plan.primary.slices.compactMap { $0.media?.path }).isSubset(of: Set(tracks.inserted.keys)) else { return nil }
        let neededAudioClips = request.audioClips + TimelineCompositionBuilder.insertedAudioClips(plan.primary)
        guard Set(neededAudioClips.map(\.sourcePath)).isSubset(of: Set(tracks.externalAudio.keys)) else { return nil }
        tracks.interactionSound = try await InteractionSoundTrack.prepare(request.interactionSound,
            plan: plan, reusing: tracks.interactionSound)
        try Task.checkCancellation()
        return try payload(request: request, plan: plan, tracks: tracks)
    }

    static func prepare(request: EditorMediaRequest) async throws -> EditorPreparedMediaPayload {
        let started = ContinuousClock.now
        defer {
            let elapsed = ContinuousClock.now - started
            performanceLog.notice("prepare media: \(elapsed.components.seconds, privacy: .public)s, sources \(request.additionalSources.count + 1, privacy: .public)")
        }
        var recordings: [UUID: TimelineRecordingSourceTracks] = [:]
        recordings[RecordingSource.primaryID] = try await loadRecording(
            screenURL: request.source?.url, cameraURL: request.camera?.url,
            microphoneURL: request.microphone?.url, manifest: request.mediaManifest,
            pointerEvents: request.pointerEvents)
        for id in referencedSourceIDs(request.sourceSequence) where id != RecordingSource.primaryID {
            try Task.checkCancellation()
            guard let input = request.additionalSources[id] else {
                throw TimelinePreviewMediaError.missingImportedRecording(name: sourceLabel(id, nil))
            }
            let events: [PointerEventRecord]
            if input.manifest.pointerEvents != nil {
                guard let pointer = input.pointer else { throw CocoaError(.fileNoSuchFile) }
                events = try ProjectStore.decodePointerEvents(at: pointer.url)
            } else { events = [] }
            do {
                recordings[id] = try await loadRecording(screenURL: input.screen?.url, cameraURL: input.camera?.url,
                    microphoneURL: input.microphone?.url, manifest: input.manifest,
                    pointerEvents: events, cameraContentCrop: input.cameraContentCrop)
            } catch let error as TimelinePreviewMediaError {
                // Naming the source costs a small read of the saved project,
                // so it stays on the failure path.
                throw error.attributed(to: sourceLabel(id, input))
            }
        }
        var plan = try mediaPlan(request: request, recordings: recordings)
        plan.recordingMatches = try await RecordingMatch.regions(for: request, plan: plan)
        let neededAudioClips = request.audioClips + TimelineCompositionBuilder.insertedAudioClips(plan.primary)
        async let insertedTask = TimelineCompositionBuilder.loadInsertedVideo(for: plan.primary)
        async let externalAudioTask = TimelineCompositionBuilder.loadExternalAudio(for: neededAudioClips)
        let interaction = try await InteractionSoundTrack.prepare(request.interactionSound, plan: plan)
        let (inserted, externalAudio) = await (insertedTask, externalAudioTask)
        return try payload(
            request: request,
            plan: plan,
            tracks: TimelinePreparedSourceTracks(
                recordings: recordings,
                recordedKeyboardActivity: recordings.values.contains { tracks in
                    tracks.pointerEvents.contains { $0.keyboardActivity != nil }
                },
                inserted: inserted,
                externalAudio: externalAudio,
                interactionSound: interaction
            )
        )
    }

    /// The recording's own name travels with its media inputs; an in-place
    /// reference can still fall back to the user's own file name.
    private static func sourceLabel(_ id: UUID, _ input: EditorRecordingSourceInput?) -> String {
        if let name = input?.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return name }
        if let path = input?.manifest.screen.relativePath, path.hasPrefix("/") {
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        return appLocalized("被导入的录制")
    }

    static func referencedSourceIDs(_ sequence: SourceSequence) -> Set<UUID> {
        // Geometry queries run while panels, splitters and the stage move.
        // Avoid copying every large RecordingSegment into filtered arrays.
        var ids: Set<UUID> = [RecordingSource.primaryID]
        if case let .edited(segments) = sequence {
            for index in segments.indices where segments[index].media == nil {
                ids.insert(segments[index].resolvedSourceID)
            }
        }
        return ids
    }

    static func mediaPlan(request: EditorMediaRequest, recordings: [UUID: TimelineRecordingSourceTracks]) throws -> ProjectTimelineMediaPlan {
        var sources: [UUID: RecordingSourceMedia] = [:]
        for (id, tracks) in recordings {
            guard let range = mediaRange(tracks.screen.timeRange) else { throw TimelinePreviewMediaError.invalidTrackRange("主录屏") }
            sources[id] = RecordingSourceMedia(
                manifest: id == RecordingSource.primaryID ? request.mediaManifest : request.additionalSources[id]?.manifest,
                videoRange: range, systemAudioRange: tracks.systemAudio.flatMap { mediaRange($0.timeRange) },
                cameraRange: tracks.camera.flatMap { mediaRange($0.timeRange) },
                microphoneRange: tracks.microphone.flatMap { mediaRange($0.timeRange) }, pointerEvents: tracks.pointerEvents,
                cameraClockTransition: tracks.cameraClockTransition)
        }
        return try ProjectTimelineMediaPlan(sourceSequence: request.sourceSequence, sources: sources)
    }

    private static func payload(request: EditorMediaRequest, plan: ProjectTimelineMediaPlan,
                                tracks: TimelinePreparedSourceTracks) throws -> EditorPreparedMediaPayload {
        guard tracks.recordings[RecordingSource.primaryID] != nil else {
            throw TimelinePreviewMediaError.missingPrimaryRecording
        }
        let composition = try TimelineCompositionBuilder.build(
            plan: plan,
            sources: tracks.recordings,
            audioClips: request.audioClips,
            speech: request.speech,
            insertedVideo: tracks.inserted,
            externalAudioTracks: tracks.externalAudio,
            interactionSound: tracks.interactionSound
        )
        let inventories = tracks.recordings.mapValues {
            EditorMediaInventories(source: inventory(video: $0.screen, audio: $0.systemAudio),
                camera: inventory(video: $0.camera, audio: nil), microphone: inventory(video: nil, audio: $0.microphone))
        }
        return EditorPreparedMediaPayload(composition: composition, sourceTracks: tracks,
                                          inventoriesBySource: inventories)
    }

    static func loadRecording(screenURL: URL?, cameraURL: URL?, microphoneURL: URL?,
                              manifest: ProjectMediaManifest?, pointerEvents: [PointerEventRecord],
                              cameraContentCrop: NormalizedCrop? = nil,
                              needsCamera: Bool = true, needsMicrophone: Bool = true,
                              needsSystemAudio: Bool = true) async throws -> TimelineRecordingSourceTracks {
        guard let screenURL, FileManager.default.fileExists(atPath: screenURL.path) else {
            throw TimelinePreviewMediaError.missingPrimaryRecording
        }
        let screenAsset = AVURLAsset(url: screenURL)
        let screen = try await loadTrack(from: screenAsset, mediaType: .video, role: "主录屏")
        func declared(_ url: URL?, reference: ProjectMediaReference?, needed: Bool, role: String) throws -> URL? {
            guard needed, reference != nil else { return nil }
            guard let url, FileManager.default.fileExists(atPath: url.path) else { throw TimelinePreviewMediaError.missingDeclaredMedia(role) }
            return url
        }
        let cameraURL = try declared(cameraURL, reference: manifest?.camera, needed: needsCamera, role: "摄像头")
        let microphoneURL = try declared(microphoneURL, reference: manifest?.microphone, needed: needsMicrophone, role: "麦克风")
        async let systemAudioTask = needsSystemAudio ? loadOptionalTrack(from: screenAsset, mediaType: .audio, role: "系统声音") : nil
        let cameraIsPrimary = cameraURL?.standardizedFileURL == screenURL.standardizedFileURL
        async let cameraTask = loadTrackIfPresent(at: cameraIsPrimary ? nil : cameraURL, mediaType: .video, role: "摄像头")
        async let microphoneTask = loadTrackIfPresent(at: microphoneURL, mediaType: .audio, role: "麦克风")
        async let detectedCropTask = cameraContentCrop == nil ? cameraContentCropIfPresent(at: cameraURL) : cameraContentCrop
        let systemAudio = try await systemAudioTask
        let camera = cameraIsPrimary ? screen : try await cameraTask
        let microphone = try await microphoneTask
        let transition = cameraIsPrimary ? nil : try CameraClockAnalysis.transition(
            camera: camera, reference: manifest?.camera)
        let detectedCrop = await detectedCropTask
        return TimelineRecordingSourceTracks(screen: screen, systemAudio: systemAudio,
            camera: camera, microphone: microphone, cameraContentCrop: detectedCrop, pointerEvents: pointerEvents,
            cameraClockTransition: transition)
    }

    static func loadTrack(
        at url: URL,
        mediaType: AVMediaType,
        role: String
    ) async throws -> LoadedTimelineTrack {
        try await loadTrack(from: AVURLAsset(url: url), mediaType: mediaType, role: role)
    }

    private static func loadTrack(
        from asset: AVURLAsset,
        mediaType: AVMediaType,
        role: String
    ) async throws -> LoadedTimelineTrack {
        guard let loaded = try await loadTrack(from: asset, mediaType: mediaType, role: role, required: true) else {
            throw TimelinePreviewMediaError.missingTrack(role)
        }
        return loaded
    }

    private static func loadTrackIfPresent(
        at url: URL?,
        mediaType: AVMediaType,
        role: String
    ) async throws -> LoadedTimelineTrack? {
        guard let url else { return nil }
        return try await loadTrack(at: url, mediaType: mediaType, role: role)
    }

    private static func cameraContentCropIfPresent(
        at url: URL?
    ) async -> NormalizedCrop? {
        guard let url else { return nil }
        // 竖屏模式相机/手机可能输出带黑边的画框：检测内容区，几何与渲染
        // 统一按裁剪后的尺寸工作，否则 PIP 里几乎全是黑边。
        return await CameraLetterboxAnalysis.normalizedContentCrop(for: url)
    }

    private static func loadOptionalTrack(
        from asset: AVURLAsset,
        mediaType: AVMediaType,
        role: String
    ) async throws -> LoadedTimelineTrack? {
        try await loadTrack(from: asset, mediaType: mediaType, role: role, required: false)
    }

    private static func loadTrack(
        from asset: AVURLAsset,
        mediaType: AVMediaType,
        role: String,
        required: Bool
    ) async throws -> LoadedTimelineTrack? {
        guard let track = try await asset.loadTracks(withMediaType: mediaType).first else {
            if required { throw TimelinePreviewMediaError.missingTrack(role) }
            return nil
        }
        let timeRange: CMTimeRange
        let preferredTransform: CGAffineTransform
        let displaySize: CGSize?
        if mediaType == .video {
            guard let (loadedRange, loadedTransform, loadedNaturalSize) = try? await track.load(
                .timeRange, .preferredTransform, .naturalSize
            ), mediaRange(loadedRange) != nil else {
                throw TimelinePreviewMediaError.invalidTrackRange(role)
            }
            timeRange = loadedRange
            preferredTransform = loadedTransform
            let transformed = CGRect(origin: .zero, size: loadedNaturalSize).applying(loadedTransform)
            let w = abs(transformed.width), h = abs(transformed.height)
            displaySize = (w.isFinite && h.isFinite && w > 0 && h > 0) ? CGSize(width: w, height: h) : nil
        } else {
            guard let loadedRange = try? await track.load(.timeRange),
                  mediaRange(loadedRange) != nil else {
                throw TimelinePreviewMediaError.invalidTrackRange(role)
            }
            timeRange = loadedRange
            preferredTransform = .identity
            displaySize = nil
        }
        return LoadedTimelineTrack(
            asset: asset,
            track: track,
            timeRange: timeRange,
            preferredTransform: preferredTransform,
            displaySize: displaySize
        )
    }

    private static func inventory(
        video: LoadedTimelineTrack?,
        audio: LoadedTimelineTrack?
    ) -> MediaAssetInventory {
        let videoRange = video.flatMap { mediaRange($0.timeRange) }
        let audioRange = audio.flatMap { mediaRange($0.timeRange) }
        return MediaAssetInventory(
            videoTimeRange: videoRange,
            audioTimeRange: audioRange
        )
    }

    private static func mediaRange(_ range: CMTimeRange) -> MediaTimeRange? {
        guard range.start.isNumeric,
              range.duration.isNumeric else { return nil }
        return MediaTimeRange(
            start: range.start.seconds,
            duration: range.duration.seconds
        )
    }
}

/// One music/effect clip inside the primary composition and its gain shape.
struct TimelineExternalAudioTrack {
    let track: AVMutableCompositionTrack
    let clip: AudioClip
    /// Full decode cost includes any leading silence, even for short cuts.
    var sourceEnd: TimeInterval?
    /// Output ranges where someone speaks; ducking clips dip under them.
    var speech: [OverlayTiming] = []

    func applyMix(to input: AVMutableAudioMixInputParameters, lead: Double?,
                  masterGain: Float, timePitchAlgorithm: AVAudioTimePitchAlgorithm) {
        if abs(clip.playbackRate - 1) > 0.000_001 { input.audioTimePitchAlgorithm = timePitchAlgorithm }
        let volume = clip.isMuted ? 0 : Float(min(max(clip.volume, 0), 1)) * masterGain
        let start = clip.timing.startTime, end = clip.timing.endTime
        let fadeIn = min(max(clip.fadeIn, 0), clip.timing.duration / 2)
        let fadeOut = min(max(clip.fadeOut, 0), clip.timing.duration / 2)
        func t(_ s: TimeInterval) -> CMTime { CMTime(seconds: s, preferredTimescale: 48_000) }
        // Separate setVolume events can interpolate through the preceding
        // clip. Explicitly hold the level between fades and ducking ramps.
        if lead == nil { input.setVolume(fadeIn > 0 ? 0 : volume, at: .zero) }
        var plateau = fadeIn > 0 ? t(start) + t(fadeIn) : t(lead ?? start)
        func hold(until limit: CMTime) {
            guard lead != nil, limit > plateau else { return }
            input.setVolumeRamp(fromStartVolume: volume, toEndVolume: volume,
                                timeRange: CMTimeRange(start: plateau, end: limit))
        }
        if fadeIn > 0 {
            input.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                                timeRange: CMTimeRange(start: t(start), duration: t(fadeIn)))
        }
        if clip.ducksUnderSpeech, clip.kind != .voiceover {
            // Merge speech ranges inside the clip, then dip to 30% with short ramps.
            let ramp = 0.25, ducked = volume * 0.3
            var spans: [(Double, Double)] = []
            for range in speech.sorted(by: { $0.startTime < $1.startTime }) {
                let a = max(range.startTime - ramp, start + fadeIn), b = min(range.endTime + ramp, end - fadeOut)
                guard b - a > ramp * 2 else { continue }
                if let last = spans.last, a <= last.1 { spans[spans.count - 1].1 = max(last.1, b) } else { spans.append((a, b)) }
            }
            for (a, b) in spans {
                hold(until: t(a))
                plateau = t(b - ramp) + t(ramp)
                input.setVolumeRamp(fromStartVolume: volume, toEndVolume: ducked, timeRange: CMTimeRange(start: t(a), duration: t(ramp)))
                input.setVolumeRamp(fromStartVolume: ducked, toEndVolume: ducked, timeRange: CMTimeRange(start: t(a + ramp), duration: t(b - a - ramp * 2)))
                input.setVolumeRamp(fromStartVolume: ducked, toEndVolume: volume, timeRange: CMTimeRange(start: t(b - ramp), duration: t(ramp)))
            }
        }
        hold(until: t(end - fadeOut))
        if fadeOut > 0 {
            input.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                                timeRange: CMTimeRange(start: t(end - fadeOut), duration: t(fadeOut)))
        }
    }
}
