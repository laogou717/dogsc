import Foundation
import RecorderCore

/// Routing for analysis only. The render, the transcript and the waveform
/// share one output clock. Playback and the saved mix stay untouched.
enum SpeechInputMode: String, Sendable {
    case narration
    case recording

    static func parse(_ raw: Any?) throws -> Self {
        guard let raw else { return .narration }
        guard let name = raw as? String, let mode = Self(rawValue: name) else {
            throw SpeechEditAnalysis.AnalysisError(message: "speechInput must be narration or recording.")
        }
        return mode
    }
}

struct SpeechAnalysisInput {
    private var media: TimelineCompositionBundle
    private var project: RecorderProject
    let regions: [SpeechEditAnalysis.Region]
    let mode: SpeechInputMode
    let microphoneSegments: Set<UUID>

    init(media: TimelineCompositionBundle, project: RecorderProject, mode: SpeechInputMode) {
        self.mode = mode
        var mix = project
        var tracks = media
        let microphoneIDs = Set(media.plan.microphone?.slices.map(\.segmentID) ?? [])
        let systemIDs = Set(media.plan.systemAudio?.slices.map(\.segmentID) ?? [])
        var mic = Set<UUID>()
        let overrides = project.timeline.primarySegmentAudioOverrides
        let clips = project.timeline.programAudioClips(audio: project.audio).filter {
            $0.videoOrigin?.isRecordingSound == true && !$0.isMuted && $0.volume > 0
        }
        // Detached recording sounds can be moved or muted independently.
        // Exclude a system part only if its own audible microphone covers it.
        if mode == .narration {
            let microphones = clips.filter { $0.videoOrigin?.microphone == true }
            let excluded = Set(clips.compactMap { clip -> UUID? in
                guard let origin = clip.videoOrigin, !origin.microphone,
                      microphones.contains(where: {
                          $0.videoOrigin?.group == origin.group &&
                          $0.timing.startTime <= clip.timing.startTime + 0.000_01 &&
                          $0.timing.endTime >= clip.timing.endTime - 0.000_01
                      }) else { return nil }
                return clip.id
            })
            tracks.externalAudio.removeAll { excluded.contains($0.clip.id) }
        }
        var rows: [SpeechEditAnalysis.Region] = []
        var inserts: [String: UUID] = [:]
        var previous: ResolvedRecordingSegment?
        for segment in media.plan.timelineMap.segments {
            defer { previous = segment }
            var values = overrides[segment.id] ?? PrimarySegmentAudioOverrides()
            let native = !segment.isInserted && values.videoAudio == nil
            let hasMic = native && microphoneIDs.contains(segment.id)
                && !(values.isMicrophoneMuted ?? project.audio.isMicrophoneMuted)
                && (values.microphoneVolume ?? project.audio.microphoneVolume) > 0
            let hasSystem = native && systemIDs.contains(segment.id)
                && !(values.isSystemMuted ?? project.audio.isSystemMuted)
                && (values.systemVolume ?? project.audio.systemVolume) > 0
            if hasMic {
                mic.insert(segment.id)
                if mode == .narration && hasSystem {
                    values.isSystemMuted = true
                    mix.timeline.primarySegmentAudioOverrides[segment.id] = values
                }
            }
            let audibleEdit = clips.contains {
                $0.timing.startTime < segment.outputEnd && segment.outputStart < $0.timing.endTime
            }
            let skipped: Double?
            if let previous, !previous.isInserted, previous.sourceID == segment.sourceID,
               native, overrides[previous.id]?.videoAudio == nil, !audibleEdit,
               segment.sourceStart > previous.sourceEnd {
                skipped = segment.sourceStart - previous.sourceEnd
            } else {
                skipped = nil
            }
            let insertedID = segment.media.map { media in
                let first = inserts[media.path] ?? segment.id
                inserts[media.path] = first
                return first
            }
            rows.append(.init(segmentID: segment.id, sourceID: segment.sourceID,
                start: segment.outputStart, end: segment.outputEnd, audible: hasMic || hasSystem || audibleEdit,
                skippedBefore: skipped, insertedSourceID: insertedID))
        }
        self.media = tracks
        self.project = mix
        regions = rows
        microphoneSegments = mic
    }

    // Retain the PCM owner until both readers finish. Avoid an AAC round trip
    // and the associated encoder delay at every transcription.
    func render(isolation: isolated (any Actor)? = #isolation) async throws -> RenderedExportAudio {
        guard let pcm = try await RenderedExportAudio.prepare(media: media, project: project,
            normalizesLoudness: false, includeExternalAudio: false) else {
            throw VideoExporterError.noAudioToExport
        }
        return pcm
    }

    func analyze(language: String, isolation: isolated (any Actor)? = #isolation) async throws
        -> (analysis: SpeechEditAnalysis, renderMS: Double, recognitionAndEvidenceMS: Double) {
        try Task.checkCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        let pcm = try await render()
        defer { withExtendedLifetime(pcm) {} }
        try Task.checkCancellation()
        let rendered = ProcessInfo.processInfo.systemUptime
        let analysis = try await SpeechEditAnalysis.analyze(url: pcm.url, language: language,
            duration: media.plan.outputDuration, regions: regions)
        try Task.checkCancellation()
        return (analysis, (rendered - start) * 1000, (ProcessInfo.processInfo.systemUptime - rendered) * 1000)
    }
}

