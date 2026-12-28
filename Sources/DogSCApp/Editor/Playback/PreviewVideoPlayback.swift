import AVFoundation
import RecorderCore

/// A long fast-forward can leave AVPlayer decoding only sync samples even
/// after the edit returns to 1x. Keep those samples on a different video track
/// so the normal decoder can preroll while the audio clock keeps running.
/// Only the player gets a copy. Export, scrubbing and project data keep the
/// original one-track composition and its exact source mappings.
enum PreviewVideoPlayback {
    @MainActor
    static func item(
        asset: AVMutableComposition, video: AVMutableCompositionTrack,
        sources: [LoadedTimelineTrack], frameRate: Int
    ) -> AVPlayerItem {
        guard let segments = video.segments,
              let firstFast = segments.firstIndex(where: isFast),
              segments[firstFast...].contains(where: { !$0.isEmpty && !isFast($0) }),
              let copy = asset.mutableCopy() as? AVMutableComposition,
              let regular = copy.track(withTrackID: video.trackID),
              let fast = copy.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return AVPlayerItem(asset: asset) }

        var sizes: [URL: CGSize] = [:]
        for source in sources { sizes[source.asset.url] = source.encodedPreviewSize }
        var canvas = CGSize.zero
        for segment in segments where !segment.isEmpty {
            guard let url = segment.sourceURL, let size = sizes[url] else { return AVPlayerItem(asset: asset) }
            canvas.width = max(canvas.width, size.width)
            canvas.height = max(canvas.height, size.height)
        }
        guard canvas.width > 0, canvas.height > 0 else { return AVPlayerItem(asset: asset) }

        var normalSegments: [AVCompositionTrackSegment] = []
        var fastSegments: [AVCompositionTrackSegment] = []
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var previousSize: CGSize?
        for segment in segments {
            let range = segment.timeMapping.target
            let accelerated = isFast(segment)
            let empty = AVCompositionTrackSegment(timeRange: range)
            normalSegments.append(accelerated ? empty : segment)
            fastSegments.append(accelerated ? segment : empty)
            let track = accelerated ? fast : regular
            let size = segment.sourceURL.flatMap { sizes[$0] } ?? canvas
            if let last = instructions.last, last.layerInstructions.first?.trackID == track.trackID,
               size == previousSize {
                last.timeRange = CMTimeRange(start: last.timeRange.start, end: range.end)
                continue
            }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            // AVVideoComposition has a single render size. Fill it without
            // letterboxing, then restore the per-source geometry in Core Image.
            if size != canvas {
                layer.setTransform(CGAffineTransform(scaleX: canvas.width / size.width,
                                                     y: canvas.height / size.height), at: range.start)
            }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = range
            instruction.enablePostProcessing = false
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            previousSize = size
        }
        do {
            try regular.validateSegments(normalSegments)
            try fast.validateSegments(fastSegments)
        } catch {
            return AVPlayerItem(asset: asset)
        }
        regular.segments = normalSegments
        fast.segments = fastSegments
        if let last = instructions.last, last.timeRange.end < copy.duration {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: copy.duration)
        }
        let composition = AVMutableVideoComposition()
        composition.instructions = instructions
        composition.renderSize = canvas
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate)))
        let item = AVPlayerItem(asset: copy)
        item.videoComposition = composition
        return item
    }

    private static func isFast(_ segment: AVCompositionTrackSegment) -> Bool {
        let mapping = segment.timeMapping
        return !segment.isEmpty && mapping.source.duration.seconds >= 2 * mapping.target.duration.seconds
    }
}

extension LoadedTimelineTrack {
    var encodedPreviewSize: CGSize? {
        guard let displaySize else { return nil }
        let size = CGRect(origin: .zero, size: displaySize).applying(preferredTransform.inverted()).size
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return nil }
        return CGSize(width: size.width.rounded(), height: size.height.rounded())
    }

    func previewTransform(renderSize: CGSize?) -> CGAffineTransform {
        guard let renderSize, let size = encodedPreviewSize, size != renderSize else { return preferredTransform }
        return CGAffineTransform(scaleX: size.width / renderSize.width, y: size.height / renderSize.height)
            .concatenating(preferredTransform)
    }
}

@MainActor
extension TimelineCompositionBundle {
    func screenPlaybackItem(asset: AVMutableComposition, frameRate: Int) -> AVPlayerItem {
        if let primaryVideoComposition {
            let item = AVPlayerItem(asset: asset)
            item.videoComposition = primaryVideoComposition
            return item
        }
        return PreviewVideoPlayback.item(asset: asset, video: primaryVideoTrack,
            sources: recordingSources.values.map(\.screen) + insertedSources.values, frameRate: frameRate)
    }

    func cameraPlaybackItem(frameRate: Int) -> AVPlayerItem? {
        guard let cameraComposition, let cameraVideoTrack else { return nil }
        return PreviewVideoPlayback.item(asset: cameraComposition, video: cameraVideoTrack,
            sources: recordingSources.values.compactMap(\.camera), frameRate: frameRate)
    }
}
