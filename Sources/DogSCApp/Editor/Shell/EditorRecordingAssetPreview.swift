import AVFoundation
import Foundation
import RecorderCore

/// A recording is its screen, camera and microphones, including their source
/// trims. Reuse the programme's media planner rather than previewing just MP4.
@MainActor
enum EditorRecordingAssetPreview {
    struct Result {
        let item: AVPlayerItem
        let camera: AVPlayerItem?
        let screenSize: CGSize
        let cameraSize: CGSize?
        let cameraCrop: NormalizedCrop
        let duration: TimeInterval
    }

    static func load(_ source: RecordingSource, audio: AudioStyle) async throws -> Result {
        let (tracks, plan) = try await source.loadTracksAndPlan(includingCamera: true)
        let id = RecordingSource.primaryID
        let bundle = try TimelineCompositionBuilder.build(plan: plan, sources: [id: tracks])
        let item = AVPlayerItem(asset: bundle.primaryComposition)
        item.audioMix = bundle.resolvedAudioMix(audio: audio, overrides: [:])
        return Result(item: item, camera: bundle.cameraComposition.map { AVPlayerItem(asset: $0) },
            screenSize: tracks.screen.displaySize ?? CGSize(width: 1920, height: 1080),
            cameraSize: tracks.camera?.displaySize, cameraCrop: tracks.cameraContentCrop ?? .full, duration: plan.outputDuration)
    }
}

extension RecordingSource {
    /// One uninterrupted source clock for bin playback and placements of a marked range.
    @MainActor func loadTracksAndPlan(includingCamera: Bool) async throws -> (TimelineRecordingSourceTracks, ProjectTimelineMediaPlan) {
        func url(_ reference: ProjectMediaReference?) -> URL? {
            reference.map { ProjectFiles.url($0.relativePath) }
        }
        let tracks = try await TimelinePreviewCompositionLoader.loadRecording(
            screenURL: url(media.screen), cameraURL: url(media.camera),
            microphoneURL: url(media.microphone), manifest: media,
            pointerEvents: [], cameraContentCrop: cameraContentCrop, needsCamera: includingCamera && capture.source != .cameraOnly)
        try Task.checkCancellation()
        func range(_ track: LoadedTimelineTrack?) -> MediaTimeRange? {
            track.flatMap { MediaTimeRange(start: $0.timeRange.start.seconds, duration: $0.timeRange.duration.seconds) }
        }
        guard let video = range(tracks.screen) else { throw TimelinePreviewMediaError.invalidTrackRange("主录屏") }
        let id = RecordingSource.primaryID
        let plan = try ProjectTimelineMediaPlan(sourceSequence: .fullRecording, sources: [id: .init(
            manifest: media, videoRange: video, systemAudioRange: range(tracks.systemAudio),
            cameraRange: range(tracks.camera), microphoneRange: range(tracks.microphone),
            cameraClockTransition: tracks.cameraClockTransition)])
        return (tracks, plan)
    }
}
