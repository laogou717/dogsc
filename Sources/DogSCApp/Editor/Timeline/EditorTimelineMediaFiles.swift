import Foundation
import RecorderCore

extension InsertedMedia {
    var timelinePicturePath: String { motionPath ?? imagePath ?? path }
}

/// Resolve relative paths against the editor that requested them, before
/// starting any thumbnail or waveform work. File metadata is read once per
/// distinct source on a committed change or activation, never per drag tick.
struct EditorTimelineMediaFiles: Equatable, Sendable {
    struct Scope: Equatable, Sendable {
        let session: EditorSessionID
        let packageURL: URL?
    }

    struct Request: Equatable, Sendable {
        let scope: Scope
        let revision: UInt64
    }

    let scope: Scope
    let inputs: [String: EditorMediaInput]
    /// Inserted media and edited audio reattached to a primary segment.
    let insertedAudio: [String: EditorMediaInput]

    nonisolated static func resolve(_ timeline: ProjectTimeline, in scope: Scope) async -> Self? {
        var paths = Set(timeline.audioClips.map(\.sourcePath))
        paths.formUnion(timeline.videoClips.lazy.map(\.sourcePath))
        paths.formUnion(timeline.stickerClips.lazy.map(\.relativePath))
        var audio = Set<String>()
        if case let .edited(segments) = timeline.sourceSequence {
            for segment in segments {
                if let media = segment.media { paths.insert(media.timelinePicturePath) }
                switch timeline.primarySegmentAudioOverrides[segment.id]?.videoAudio {
                case .linked(let parts): audio.formUnion(parts.lazy.map(\.sourcePath))
                case .detached: break
                case nil:
                    if let path = segment.media?.ownAudioPath { audio.insert(path) }
                }
            }
        }
        paths.formUnion(audio)
        let session = scope.packageURL.map(RecordingSession.init(packageURL:))
        var inputs: [String: EditorMediaInput] = [:]
        for path in paths where !path.isEmpty {
            guard !Task.isCancelled else { return nil }
            let url: URL?
            if path.hasPrefix("/") {
                url = URL(fileURLWithPath: path).standardizedFileURL
            } else {
                url = session.flatMap { ProjectStore.resolveMediaPath(path, session: $0) }
            }
            if let input = EditorMediaInput(url), input.version.fileSize != nil {
                inputs[path] = input
            }
        }
        return Self(scope: scope, inputs: inputs, insertedAudio: inputs.filter { audio.contains($0.key) })
    }
}
