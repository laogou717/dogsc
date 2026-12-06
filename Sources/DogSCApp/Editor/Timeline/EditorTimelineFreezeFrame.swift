import AppKit
import AVFoundation
import RecorderCore
import SwiftUI

extension EditorTimelineView {
    var canFreezeAtPlayhead: Bool {
        guard visualTransferTask == nil, ProjectFiles.package != nil,
              let prepared = mediaSession.prepared,
              prepared.request.sourceSequence.withoutSceneStyles == editorStore.project.timeline.sourceSequence.withoutSceneStyles else {
            return false
        }
        return !prepared.plan.primary.slices.isEmpty
    }

    func freezeAtPlayhead() {
        let time = playbackController.latestOutputTime
        guard let target = resolveFreezeTarget(at: time, in: editorStore.project) else { return }
        freezeFrame(target)
    }

    private func resolveFreezeTarget(at time: Double, in project: RecorderProject) -> EditorSelection? {
        let tolerance: Double = 0.002
        if case let .videoClip(id) = editorStore.selection,
           let video = project.timeline.videoClips.first(where: { $0.id == id }),
           time >= video.timing.startTime - tolerance,
           time <= video.timing.endTime + tolerance {
            return .videoClip(id)
        }
        guard let prepared = mediaSession.prepared,
              prepared.request.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles else {
            return nil
        }
        if let slice = prepared.plan.primary.slice(atOutputTime: time) {
            return .primarySegment(slice.segmentID)
        }
        if let last = prepared.plan.primary.slices.last,
           abs(time - prepared.plan.primary.outputDuration) <= tolerance {
            return .primarySegment(last.segmentID)
        }
        return nil
    }

    private func freezeFrame(_ selection: EditorSelection) {
        guard visualTransferTask == nil, let package = ProjectFiles.package else { return }
        playbackController.pause(revealingPlayhead: false)
        let time = playbackController.latestOutputTime
        let original = editorStore.project
        let durations = sourceDurations
        let holdID = UUID()
        let folder = package.appendingPathComponent("Inserted", isDirectory: true)
        let movie = folder.appendingPathComponent("freeze-\(holdID).mov")
        visualTransferTask = Task { @MainActor in
            defer { visualTransferTask = nil }
            do {
                let image: CGImage
                switch selection {
                case let .videoClip(id):
                    guard let video = original.timeline.videoClips.first(where: { $0.id == id }),
                          time >= video.timing.startTime - 0.002,
                          time <= video.timing.endTime + 0.002 else { throw ProjectTimelineEditingError.splitOutsideSegment }
                    let sampleTime = min(max(time, video.timing.startTime), max(video.timing.endTime - 1.0 / 600.0, video.timing.startTime))
                    image = try await FreezeFrameMedia.overlayImage(video, at: sampleTime)
                    try await FreezeFrameMedia.prepareTail(in: package)
                case let .primarySegment(id):
                    guard let prepared = mediaSession.prepared,
                          prepared.request.sourceSequence.withoutSceneStyles == original.timeline.sourceSequence.withoutSceneStyles
                    else { throw RecordingImportError.changed }
                    let outputDuration = prepared.plan.primary.outputDuration
                    let resolvedSliceID = prepared.plan.primary.slice(atOutputTime: time)?.segmentID
                        ?? (abs(time - outputDuration) <= 0.002 ? prepared.plan.primary.slices.last?.segmentID : nil)
                    guard resolvedSliceID == id else { throw RecordingImportError.changed }
                    let renderTime = min(max(time, 0), max(outputDuration - 1.0 / 600.0, 0))
                    var primary = original
                    // Only the selected main picture belongs in this still. Independent
                    // titles, overlays and their sound keep their own timeline edits.
                    primary.timeline.videoClips = []
                    primary.timeline.stickerClips = []
                    primary.timeline.animationClips = []
                    primary.timeline.subtitleCues = []
                    let size = mediaSession.canvasSourceSize(for: original)
                    guard size.width > 0, size.height > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    let crop = original.canvas.crop.clamped()
                    let dimensions = original.canvas.pixelDimensions(resolution: .source,
                        sourceAspectRatio: size.width / size.height * crop.width / crop.height,
                        sourcePixelSize: CanvasDimensions(width: Int(size.width), height: Int(size.height)))
                    let canvas = CGSize(width: dimensions.width, height: dimensions.height)
                    var backgrounds: [String: URL] = [:]
                    for source in primary.sceneBackgroundSources {
                        if let key = source.sceneResourceKey { backgrounds[key] = context.wallpaperURL(for: source) }
                    }
                    let cursors = Dictionary(uniqueKeysWithValues: CursorAssetLibrary.renderAssets.compactMap { asset in
                        asset.renderSource().map { (asset.id, $0) }
                    })
                    let renderer = AgentCanvasSnapshot(project: primary, media: prepared.composition, canvas: canvas,
                        backgrounds: backgrounds, cursors: cursors, package: package)
                    image = try await renderer.render(at: renderTime, sourceOnly: false,
                        maxDimension: max(canvas.width, canvas.height)).image
                default: return
                }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try await FreezeFrameMedia.write(image, to: movie)
                let length = try await OverlayVideoSource.end(of: movie)
                try Task.checkCancellation()
                guard ProjectFiles.package == package, editorStore.project == original else { throw RecordingImportError.changed }
                var still = InsertedMedia(path: ProjectFiles.portable(movie.path), fileDuration: length,
                    name: appLocalized("定格"), sourceAspectRatio: Double(image.width) / Double(image.height))
                still.stillRole = .freeze
                let updated: ProjectTimeline
                switch selection {
                case let .videoClip(id):
                    updated = try ProjectTimelineEditing.freezeOverlay(in: original.timeline, clipID: id, at: time,
                        still: still, duration: 2, id: holdID, tail: FreezeFrameMedia.tail, sourceDurations: durations)
                case let .primarySegment(id):
                    updated = try ProjectTimelineEditing.freezePrimary(in: original.timeline, segmentID: id, at: time,
                        still: still, duration: 2, id: holdID, sourceDurations: durations)
                default: return
                }
                try editorStore.replaceTimeline(with: updated, actionName: "定格")
                if case .primarySegment = selection { selectPrimarySegment(holdID) }
                else { activateTimelineSelection(.videoClip(holdID), extendingWith: []) }
            } catch {
                try? FileManager.default.removeItem(at: movie)
                if !(error is CancellationError) { onError(appErrorDescription(error)) }
            }
        }
    }
}

enum FreezeFrameMedia {
    static var tail: InsertedMedia {
        var media = InsertedMedia(path: "Inserted/freeze-tail-clock.mov", fileDuration: 1, name: appLocalized("黑场"))
        media.stillRole = .overlayTail
        return media
    }

    static func prepareTail(in package: URL) async throws {
        let url = package.appendingPathComponent(tail.path)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let temporary = try await StillVideoMaker.makeImageStandIn(into: url.deletingLastPathComponent(), duration: 1)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do { try FileManager.default.moveItem(at: temporary, to: url) }
        catch CocoaError.fileWriteFileExists { }
    }

    static func overlayImage(_ clip: VideoClip, at time: Double) async throws -> CGImage {
        let asset = AVURLAsset(url: ProjectFiles.url(clip.sourcePath))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await track.load(.timeRange)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let local = FrameVideoScene(clip: clip, at: time).sourceTime
        let target = CMTimeAdd(range.start, CMTime(seconds: local, preferredTimescale: 1_000_000_000))
        return try await generator.image(at: target).image
    }

    static func write(_ image: CGImage, to url: URL) async throws {
        let width = (image.width + 1) / 2 * 2
        let height = (image.height + 1) / 2 * 2
        try await StillVideoMaker.write(to: url, width: width, height: height, fps: 1, duration: 1, codec: .proRes4444) { context, _ in
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }
}
