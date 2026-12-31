import Foundation
import RecorderCore

/// The assistant can resume in a fresh CLI process. Keep the identity of the
/// last completed mix, never a second audio file or a partial export.
struct AgentProgramAudio {
    struct Mix: Equatable {
        let thread: String?
        let request: EditorMediaRequest
        let duration: Double
        let normalizes: Bool
        let audio: AudioStyle
        let overrides: [UUID: PrimarySegmentAudioOverrides]
        let clips: [AudioClip]
        let speech: [OverlayTiming]
        let system: Bool
        let microphone: Bool
        let loaded: [AudioClip]
        let cues: [InteractionSoundPlan.Cue]
        let files: Set<EditorMediaFileVersion>

        @MainActor
        init?(thread: String?, project: RecorderProject, prepared: EditorPreparedMedia) {
            let request = prepared.request
            let program = project.timeline.programAudioClips(audio: project.audio)
            guard request.sourceSequence.matchesStructure(of: project.timeline.sourceSequence),
                  request.matchesPreparationManifests(project),
                  request.matchesAudioPlacement(program),
                  request.interactionSound == InteractionSoundPlan(project: project) else { return nil }
            let media = prepared.composition
            let inventory = PreparedMovieKey.LoadedAudio(media)
            let native = [request.source, request.microphone] + request.additionalSources.values.flatMap {
                [$0.screen, $0.microphone]
            }
            guard native.compactMap({ $0 }).allSatisfy({ $0.version == EditorMediaFileVersion(url: $0.url) })
            else { return nil }
            self.thread = thread
            self.request = request
            duration = prepared.outputDuration
            normalizes = AppPreferences.isAudioLoudnessNormalizationEnabled
            audio = project.audio
            overrides = project.timeline.primarySegmentAudioOverrides
            clips = program + TimelineCompositionBuilder.insertedAudioClips(media.plan.primary)
            speech = clips.contains(where: \.ducksUnderSpeech) ? project.timeline.speechForDucking : []
            system = inventory.system
            microphone = inventory.microphone
            loaded = inventory.external
            cues = inventory.interaction
            files = Set(Set(clips.map(\.sourcePath)).map { EditorMediaFileVersion(url: ProjectFiles.url($0)) })
        }
    }

    let mix: Mix
    let url: URL
    private let version: EditorMediaFileVersion

    init?(mix: Mix, url: URL) {
        let version = EditorMediaFileVersion(url: url)
        guard (version.fileSize ?? 0) > 0, version.modificationDate != nil,
              (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                  $0.isRegularFile == true && $0.isSymbolicLink != true
              }) == true else { return nil }
        self.mix = mix
        self.url = url
        self.version = version
    }

    func matches(_ current: Mix) -> Bool {
        mix == current && version == EditorMediaFileVersion(url: url)
    }

    /// Preserve the exact requested path. FileManager clones on supported
    /// volumes. Never hard-link two writable files in a conversation.
    func stageCopy(to temporary: URL) async throws -> Bool {
        try Task.checkCancellation()
        let source = url
        let copied = await Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.copyItem(at: source, to: temporary)
                return true
            } catch { return false }
        }.value
        try Task.checkCancellation()
        guard copied, matches(mix), EditorMediaFileVersion(url: temporary).fileSize == version.fileSize else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }
}

/// Speech evidence is immutable for one analysis and paging request. Screen
/// results are valid only while their actual sample jobs and source files
/// match. Footage and timeline metadata are always read from the live edit.
struct AgentSpeechPages {
    struct Query: Equatable {
        let analysis: String
        let from: Double
        let limit: Double
        let frameRate: Int
        let review: Bool
        let words: Bool
        let waveform: Bool
    }

    struct Screens {
        let jobs: [SpeechScreenReview.Job]
        let files: Set<EditorMediaFileVersion>
        let evidence: [SpeechScreenReview.Result]

        static func versions(_ jobs: [SpeechScreenReview.Job]) -> Set<EditorMediaFileVersion> {
            Set(Set(jobs.flatMap { $0.frames.map(\.url) }).map { EditorMediaFileVersion(url: $0) })
        }
    }

    struct Page {
        let query: Query
        let end: Double
        let data: Data
        var screens: Screens?
    }

    private var pages = [Page]()
    private var bytes = 0
    private let budget = 8 * 1024 * 1024

    func page(for query: Query) -> Page? {
        pages.last { $0.query == query }
    }

    mutating func remember(_ page: Page) {
        guard page.data.count <= budget else { return }
        if let index = pages.firstIndex(where: { $0.query == page.query }) {
            bytes -= pages.remove(at: index).data.count
        }
        pages.append(page)
        bytes += page.data.count
        while pages.count > 48 || bytes > budget { bytes -= pages.removeFirst().data.count }
    }
}

/// Serialize only program mixdowns. After the current writer installs its
/// result the next caller can reuse it, even if it requested a different file.
/// Cancelling a queued request must never cancel another caller's render.
@MainActor
final class AgentAudioExportQueue {
    private var busy = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    var waitingCount: Int { waiters.count }

    func acquire() async throws {
        try Task.checkCancellation()
        guard busy else { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
                waiters.remove(at: index).1.resume(throwing: CancellationError())
            }
        }
    }

    func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().1.resume() }
    }
}
