import AVFoundation
import Foundation
import RecorderCore

/// A cheap edit-decision composition over reusable source PCM. No rendered
/// timeline file, loudness scan or DSP is invalidated by a cut or fader edit.
final class PreparedTimelineAudio {
    // Only immutable source assets cross preparation tasks; composition edits stay isolated.
    struct Source: @unchecked Sendable {
        let owner: PreparedAudioSource
        let loaded: LoadedTimelineTrack
    }
    let composition: AVMutableComposition
    let normalized: Bool
    let sources: [AudioSourceKey: Source]
    private let bundle: TimelineCompositionBundle
    func interactionPeak(for mix: InteractionSoundMix, in range: MediaTimeRange) -> Float {
        bundle.interactionSource?.peak(for: mix, in: range) ?? 0
    }
    private let mixBundle: TimelineCompositionBundle
    private struct Recording {
        let system: PreparedAudioSource?
        let microphone: PreparedAudioSource?
    }
    private let recordings: [UUID: Recording]
    private let microphoneSegments: Set<UUID>
    private let externalSources: [UUID: PreparedAudioSource]

    private init(bundle: TimelineCompositionBundle, composition: AVMutableComposition,
                 normalized: Bool, sources: [AudioSourceKey: Source], externalSources: [UUID: PreparedAudioSource],
                 lanes: [[CMPersistentTrackID]]) {
        let layout = PreviewAudioLayout.compact(composition, bundle: bundle, lanes: lanes)
        self.bundle = bundle
        self.mixBundle = layout?.mixBundle ?? bundle
        self.composition = layout?.composition ?? composition
        self.normalized = normalized
        self.sources = sources
        self.externalSources = externalSources
        microphoneSegments = Set(bundle.plan.microphone?.slices.map(\.segmentID) ?? [])
        // Resolve files once. A live fader change should only touch levels.
        func source(_ track: LoadedTimelineTrack?, system: Bool) -> PreparedAudioSource? {
            guard let track else { return nil }
            let path = track.asset.url.standardizedFileURL.path
            return sources.first {
                $0.key.file.standardizedPath == path && $0.key.trackID == track.track.trackID
                    && $0.key.boostsLoudness && ($0.key.calibration == .system) == system
            }?.value.owner
        }
        recordings = normalized ? bundle.recordingSources.mapValues {
            Recording(system: source($0.systemAudio, system: true), microphone: source($0.microphone, system: false))
        } : [:]
    }

    static func prepare(_ bundle: TimelineCompositionBundle, normalized: Bool,
                        forPlayback: Bool = false, reusing previous: PreparedTimelineAudio? = nil, cache: AudioSourceCache = .shared,
                        isolation: isolated (any Actor)? = #isolation) async throws -> PreparedTimelineAudio {
        try await build(bundle, normalized: normalized, forPlayback: forPlayback,
                        cachedSources: previous?.sources ?? [:], cache: cache)
    }

    fileprivate static func build(_ bundle: TimelineCompositionBundle, normalized: Bool, forPlayback: Bool,
                                  cachedSources: [AudioSourceKey: Source], cache: AudioSourceCache,
                                  isolation: isolated (any Actor)? = #isolation) async throws -> PreparedTimelineAudio {
        try Task.checkCancellation()
        let lanes = forPlayback ? PreviewAudioLayout.sharedLanes(bundle, normalized: normalized) : []
        if normalized || !lanes.isEmpty {
            do {
                return try await prepareSources(bundle, normalized: normalized, lanes: lanes,
                    cachedSources: cachedSources, cache: cache)
            } catch {
                try Task.checkCancellation()
                // Decoding for quicker raw playback is optional. A cache or
                // conversion failure must not prevent opening the project.
                if normalized { throw error }
            }
        }
        return PreparedTimelineAudio(bundle: bundle, composition: bundle.primaryComposition,
            normalized: false, sources: [:], externalSources: [:], lanes: [])
    }

    private static func prepareSources(_ bundle: TimelineCompositionBundle, normalized: Bool,
                                       lanes: [[CMPersistentTrackID]], cachedSources: [AudioSourceKey: Source],
                                       cache: AudioSourceCache, isolation: isolated (any Actor)? = #isolation) async throws -> PreparedTimelineAudio {
        let shared = Set(lanes.joined())
        // The sound banks are already mastered. Leave their sparse edits
        // intact and out of the persistent source-analysis cache.
        let tracks = (bundle.recordingAudioTracks + bundle.externalAudio.map(\.track)).filter {
            normalized || shared.contains($0.trackID)
        }
        let composition = bundle.primaryComposition.mutableCopy() as! AVMutableComposition
        var sources: [AudioSourceKey: Source] = [:]
        var externalSources: [UUID: PreparedAudioSource] = [:]
        var versions: [URL: EditorMediaFileVersion] = [:]
        let audioRoles = Dictionary(uniqueKeysWithValues: bundle.recordingAudio.map { ($0.track.trackID, $0.role) })
        let externalByTrack = Dictionary(uniqueKeysWithValues: bundle.externalAudio.map { ($0.track.trackID, $0.clip) })
        var trackKeys: [[AudioSourceKey?]] = []
        var missing: [AudioSourceKey] = []
        var seen = Set<AudioSourceKey>()
        for original in tracks {
            try Task.checkCancellation()
            let role = audioRoles[original.trackID]
            let clip = externalByTrack[original.trackID]
            let origin = clip?.videoOrigin
            let system = role == .system || (origin?.isRecordingSound == true && origin?.microphone == false)
            let voice = role == .microphone || clip?.kind == .voiceover || origin?.normalizesAsVoice == true
            var keys: [AudioSourceKey?] = []
            for segment in original.segments {
                if segment.isEmpty { keys.append(nil); continue }
                guard let url = segment.sourceURL else { throw VideoExporterError.exportFailed("声音素材地址无效") }
                let version = versions[url] ?? EditorMediaFileVersion(url: url)
                versions[url] = version
                let key = AudioSourceKey(file: version, trackID: segment.sourceTrackID,
                    boostsLoudness: normalized && (system || voice), calibration: normalized && system ? .system : nil)
                keys.append(key)
                if seen.insert(key).inserted {
                    if let existing = cachedSources[key] { sources[key] = existing }
                    else { missing.append(key) }
                }
            }
            trackKeys.append(keys)
        }
        // Independent recordings prepare concurrently, bounded to two readers
        // so a large project cannot flood storage or starve video decoding.
        try await withThrowingTaskGroup(of: (AudioSourceKey, Source).self) { group in
            func enqueue(_ key: AudioSourceKey) {
                group.addTask {
                    guard let owner = try await cache.source(for: key) else {
                        throw VideoExporterError.exportFailed("声音素材准备失败")
                    }
                    return (key, Source(owner: owner, loaded: try await owner.loadSource()))
                }
            }
            var next = 0
            while next < min(2, missing.count) { enqueue(missing[next]); next += 1 }
            while let (key, source) = try await group.next() {
                sources[key] = source
                if next < missing.count { enqueue(missing[next]); next += 1 }
            }
        }
        for (original, keys) in zip(tracks, trackKeys) {
            try Task.checkCancellation()
            if let copy = composition.track(withTrackID: original.trackID) { composition.removeTrack(copy) }
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: original.trackID)
            else { throw VideoExporterError.exportFailed("无法准备声音合成轨") }
            for (segment, key) in zip(original.segments, keys) {
                guard let key, let source = sources[key] else {
                    track.insertEmptyTimeRange(segment.timeMapping.target)
                    continue
                }
                if let clip = externalByTrack[original.trackID] { externalSources[clip.id] = source.owner }
                try track.insertTimeRange(segment.timeMapping.source, of: source.loaded.track,
                    at: segment.timeMapping.target.start)
                if segment.timeMapping.source.duration != segment.timeMapping.target.duration {
                    track.scaleTimeRange(CMTimeRange(start: segment.timeMapping.target.start,
                        duration: segment.timeMapping.source.duration), toDuration: segment.timeMapping.target.duration)
                }
            }
        }
        return PreparedTimelineAudio(bundle: bundle, composition: composition, normalized: normalized,
            sources: sources, externalSources: externalSources, lanes: lanes)
    }

    func tracks(includeExternalAudio: Bool = true) -> [AVCompositionTrack] {
        (includeExternalAudio ? bundle.mixedAudioTracks : bundle.speechAudioTracks)
            .compactMap { composition.track(withTrackID: $0.trackID) }
    }

    /// Each recording has just one calibrated system PCM. Undo its lift when
    /// the microphone is contributing so background sound stays under speech.
    /// Muting either fader never invalidates a source or changes the edit.
    private func detachedMicrophones(_ external: [TimelineExternalAudioTrack]) -> [UUID: [OverlayTiming]] {
        var voices: [UUID: [OverlayTiming]] = [:]
        for item in external {
            let clip = item.clip
            guard let origin = clip.videoOrigin, origin.isRecordingSound, origin.microphone,
                  !clip.isMuted, clip.volume > 0, externalSources[clip.id]?.hasSignal == true else { continue }
            voices[origin.group, default: []].append(clip.timing)
        }
        return voices
    }

    func mix(audio: AudioStyle, overrides: [UUID: PrimarySegmentAudioOverrides],
             externalClips: [AudioClip]? = nil, speech: [OverlayTiming]? = nil,
             includeExternalAudio: Bool = true) -> AVAudioMix? {
        var ranges = bundle.primarySegmentAudioMixRanges(audio: audio, overrides: overrides)
        var external = mixBundle.externalAudioWithSegmentVolumes(overrides, externalClips: externalClips, speech: speech)
        var masterGain: Float = 1
        if normalized {
            var events: [(time: Double, gain: Float)] = []
            for (index, segment) in bundle.plan.timelineMap.segments.enumerated() {
                guard segment.media == nil, let source = recordings[segment.sourceID] else { continue }
                let microphone = microphoneSegments.contains(segment.id) ? source.microphone : nil
                var systemPeak: Float = 0
                if let system = source.system {
                    let underVoice = ranges[index].microphoneTrackVolume > 0 && microphone?.hasSignal == true
                    systemPeak = system.balance(volume: &ranges[index].systemTrackVolume, underVoice: underVoice)
                }
                let range = ranges[index]
                let peak = systemPeak + (microphone?.peak ?? 0) * range.microphoneTrackVolume
                events.append((range.range.start.seconds, peak))
                events.append((range.range.end.seconds, -peak))
            }
            let voices = detachedMicrophones(external)
            for index in external.indices {
                let item = external[index]
                var clip = item.clip
                guard !clip.isMuted, clip.volume > 0, let source = externalSources[clip.id],
                      includeExternalAudio || clip.kind == .voiceover || clip.videoOrigin?.isRecordingSound == true else { continue }
                var volume = Float(min(clip.volume, 1))
                var peak = source.peak * volume
                if let origin = clip.videoOrigin, origin.isRecordingSound, !origin.microphone,
                   voices[origin.group]?.contains(where: {
                       $0.startTime < clip.timing.endTime && $0.endTime > clip.timing.startTime
                   }) == true {
                    peak = source.balance(volume: &volume, underVoice: true)
                    clip.volume = Double(volume)
                    external[index] = TimelineExternalAudioTrack(track: item.track, clip: clip,
                        sourceEnd: item.sourceEnd, speech: item.speech)
                }
                events.append((clip.timing.startTime, peak))
                events.append((clip.timing.endTime, -peak))
            }
            var sum: Float = 0
            var maximum: Float = 0
            for event in events.sorted(by: { $0.time == $1.time ? $0.gain < $1.gain : $0.time < $1.time }) {
                sum += event.gain
                maximum = max(maximum, sum)
            }
            // Shared linear headroom prevents summed sources from clipping;
            // it changes only native volume coefficients, never PCM files.
            if includeExternalAudio, let interaction = bundle.interactionSource {
                maximum += interaction.peak(for: audio.soundMix)
            }
            if maximum > AudioSourceProcessor.ceiling { masterGain = AudioSourceProcessor.ceiling / maximum }
        }
        return mixBundle.resolvedAudioMix(audio: audio, ranges: ranges, external: external,
            includeExternalAudio: includeExternalAudio, timePitchAlgorithm: .spectral,
            masterGain: masterGain)
    }
}

private extension PreparedAudioSource {
    // A short spoken take can be below the meter's minimum block count.
    var hasSignal: Bool { profile.hasAudibleProgramAudio || peak > 0.01 }

    /// Native playback only supports gains up to unity. A calibrated recording
    /// can serve solo and background cuts from the same source file.
    func balance(volume: inout Float, underVoice: Bool) -> Float {
        guard underVoice, profile.calibrationGain > 1 else { return peak * volume }
        let original = (profile.originalPeak ?? 0) * volume
        volume /= profile.calibrationGain
        return max(original, peak * volume)
    }
}

/// The source composition is frozen when the media session publishes it.
/// Lane compaction and normalization only edit private mutable copies. No
/// player or live fader state crosses over to this one-shot builder.
struct PreviewAudioPreparation: @unchecked Sendable {
    let bundle: TimelineCompositionBundle

    struct Result: @unchecked Sendable {
        let timeline: PreparedTimelineAudio
        let mix: AVAudioMix?
    }

    // Stay in the installing task so a newer edit cancels decode and mix
    // together. Swift 6.0/6.1 already run nonisolated async off the caller.
    #if compiler(>=6.2)
    @concurrent
    #endif
    func build(normalized: Bool, cachedSources: [AudioSourceKey: PreparedTimelineAudio.Source],
               cache: AudioSourceCache, audio: AudioStyle,
               overrides: [UUID: PrimarySegmentAudioOverrides], externalClips: [AudioClip]?,
               speech: [OverlayTiming]?) async throws -> Result {
        let timeline = try await PreparedTimelineAudio.build(bundle, normalized: normalized,
            forPlayback: true, cachedSources: cachedSources, cache: cache)
        try Task.checkCancellation()
        let mix = timeline.mix(audio: audio, overrides: overrides,
                               externalClips: externalClips, speech: speech)
        return Result(timeline: timeline, mix: mix)
    }
}
