import AVFoundation
import CoreImage
import Foundation

/// EDT-054: frames of overlay videos for preview and export. One reader per
/// clip reads forward sequentially (cheap during playback and export) and is
/// recreated at the requested time after a backwards or long jump.
actor VideoOverlayDecoder {

    private final class Reader {
        let path: String
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let transform: CGAffineTransform
        let trackRange: CMTimeRange
        var current: (time: Double, image: CIImage)?
        var next: CMSampleBuffer?
        var opaque: Bool?
        init(path: String, reader: AVAssetReader, output: AVAssetReaderTrackOutput, transform: CGAffineTransform, trackRange: CMTimeRange) {
            self.path = path
            self.reader = reader
            self.output = output
            self.trackRange = trackRange
            self.transform = transform
        }

        deinit {
            reader.cancelReading()
        }

        func cancel() {
            reader.cancelReading()
            next = nil
        }
    }

    // A scope is issued on the surface's serial render queue. Delivery to
    // this actor can be reordered, including across asynchronous track loads.
    struct Scope: Sendable {
        private(set) var revision: UInt64 = 0
        private(set) var ids = Set<UUID>()

        mutating func update(_ live: Set<UUID>) -> Bool {
            guard ids != live else { return false }
            ids = live
            revision &+= 1
            return true
        }
    }
    private var scope = Scope()
    private var readers: [UUID: Reader] = [:]
    private var opening: [UUID: UUID] = [:]
    var retainedClipIDs: Set<UUID> { Set(readers.keys) }

    func apply(_ requested: Scope) {
        guard requested.revision > scope.revision else { return }
        scope = requested
        opening = opening.filter { requested.ids.contains($0.key) }
        for id in readers.keys where !requested.ids.contains(id) {
            readers.removeValue(forKey: id)?.cancel()
        }
    }

    func frame(clip id: UUID, path: String, at time: Double, scope request: Scope? = nil) async -> CIImage? {
        if let request {
            apply(request)
            guard scope.ids.contains(id) else { return nil }
        }
        guard !Task.isCancelled else { return nil }
        guard time.isFinite, time >= 0 else { return nil }
        if let reader = readers[id], reader.path == path, time >= reader.trackRange.duration.seconds { return nil }
        if let reader = readers[id], reader.path == path, let current = reader.current,
           time >= current.time - 0.0005 {
            // Decoded VFR samples often have no duration. The next timestamp
            // bounds the current frame, even across a multi-second still.
            // Only fetch a lookahead here if we'd otherwise reopen the file.
            if reader.next == nil, time - current.time >= 0.5, reader.reader.status == .reading {
                reader.next = reader.output.copyNextSampleBuffer()
            }
            if let next = reader.next {
                let nextTime = (next.presentationTimeStamp - reader.trackRange.start).seconds
                if nextTime > time + 0.0005 { return current.image }
                if time - nextTime < 0.5 { return advance(reader, to: time) }
            } else if reader.reader.status == .completed {
                return current.image
            } else if time - current.time < 0.5 {
                return advance(reader, to: time)
            }
        }
        readers.removeValue(forKey: id)?.cancel()
        let token = UUID()
        opening[id] = token
        let result = await makeReader(path: path, from: time)
        guard opening[id] == token else { return nil }
        opening.removeValue(forKey: id)
        guard !Task.isCancelled, let reader = result else { return nil }
        readers[id] = reader
        return advance(reader, to: time)
    }

    /// Only the preview can skip a covered background. A BGRA output buffer
    /// alone says nothing about whether the source had transparency.
    func previewFrame(clip id: UUID, path: String, at time: Double, scope: Scope) async -> (CIImage, Bool)? {
        guard let image = await frame(clip: id, path: path, at: time, scope: scope) else { return nil }
        guard let reader = readers[id], reader.current?.image === image else { return (image, false) }
        if let opaque = reader.opaque { return (image, opaque) }
        let opaque: Bool
        if reader.transform == .identity,
           let (formats, traits) = try? await reader.output.track.load(.formatDescriptions, .mediaCharacteristics),
           !traits.contains(.containsAlphaChannel), !formats.isEmpty {
            opaque = formats.allSatisfy {
                let codec = CMFormatDescriptionGetMediaSubType($0)
                return codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
            }
        } else {
            opaque = false
        }
        reader.opaque = opaque
        return (image, opaque)
    }

    private func advance(_ reader: Reader, to time: Double) -> CIImage? {
        while !Task.isCancelled {
            enum Step { case keepGoing, finished(CIImage?) }
            let step = autoreleasepool { () -> Step in
                let sample = reader.next ?? reader.output.copyNextSampleBuffer()
                reader.next = nil
                guard let sample else {
                    return .finished(reader.reader.status == .completed ? reader.current?.image : nil)
                }
                let pts = (sample.presentationTimeStamp - reader.trackRange.start).seconds
                if pts > time + 0.0005, reader.current != nil {
                    reader.next = sample
                    return .finished(reader.current?.image)
                }
                if let buffer = sample.imageBuffer {
                    let image = CIImage(cvImageBuffer: buffer).oriented(forTransform: reader.transform)
                    reader.current = (pts, image)
                }
                if pts >= time - 0.0005 { return .finished(reader.current?.image) }
                return .keepGoing
            }
            if case let .finished(image) = step { return image }
        }
        return nil
    }

    private func makeReader(path: String, from time: Double) async -> Reader? {
        let asset = AVURLAsset(url: ProjectFiles.url(path))
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (range, transform) = try? await track.load(.timeRange, .preferredTransform),
              time < range.duration.seconds,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        // AVAssetReader handles GOP preroll internally. Leave just enough
        // margin for advance() to resolve timestamps on a sample boundary.
        let start = range.start + CMTime(seconds: max(time - 0.001, 0), preferredTimescale: 60_000)
        reader.timeRange = CMTimeRange(start: start, end: range.end)
        guard !Task.isCancelled, reader.startReading() else { return nil }
        return Reader(path: path, reader: reader, output: output, transform: transform, trackRange: range)
    }
}

private extension CIImage {
    func oriented(forTransform transform: CGAffineTransform) -> CIImage {
        guard transform != .identity else { return self }
        let rotated = transformed(by: transform)
        return rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX, y: -rotated.extent.minY))
    }
}


/// Keep decode starts bounded across the visible stack. Queued entries hold
/// IDs only, so a seek always picks up fresh times and never replays a backlog.
/// Round robin also gives a slow layer a slot during continuous playback.
struct PreviewVideoSlots {
    static let limit = 3
    private var waiting: [UUID] = []

    mutating func retain(_ live: Set<UUID>) {
        waiting.removeAll { !live.contains($0) }
    }

    mutating func admit(_ needed: [UUID], running: Int) -> Set<UUID> {
        if needed.isEmpty {
            waiting.removeAll(keepingCapacity: true)
            return []
        }
        let required = Set(needed)
        retain(required)
        var queued = Set(waiting)
        for id in needed where queued.insert(id).inserted { waiting.append(id) }
        let count = min(waiting.count, max(Self.limit - running, 0))
        let result = Set(waiting.prefix(count))
        waiting.removeFirst(count)
        return result
    }
}
