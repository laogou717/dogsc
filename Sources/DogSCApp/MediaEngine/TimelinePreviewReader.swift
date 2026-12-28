import AVFoundation
import CoreImage
import Foundation
import Metal

/// Shared with the display-link queue. Only exact, already decoded frames
/// cross the lock. Disk access, seeking and decoding run on a single worker.
final class TimelinePreviewReader: @unchecked Sendable {
    private struct Section {
        let frames: Range<Int>
        let key: String
        let file: PreparedVideoFile
        let drawsSubtitle: Bool
        var origin: Int { file.span.firstFrame - file.storedFirstFrame }
    }

    struct Picture {
        let buffer: CVPixelBuffer
        let drawsSubtitle: Bool
    }

    private struct Request: Equatable {
        let first: Int
        let revision: UInt64
    }

    let load = PreviewFrameLoad()
    private var sections: [Section] = []
    private static let fps = TimelinePreviewRange.fps
    private static let ahead = 8
    private let lock = NSLock()
    private var invalid = false
    private var running = false
    private var revision: UInt64 = 0
    private var lastFrame: Int?
    private var requested: Int?
    private var pictures = [Int: Picture]()

    init(pieces: [TimelinePreviewPiece]) {
        update(pieces)
    }

    private static func firstSection(_ sections: [Section], at frame: Int) -> Int {
        var low = 0
        var high = sections.count
        while low < high {
            let mid = (high + low) / 2
            if sections[mid].frames.upperBound <= frame { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func target(for frame: Int) -> Int? {
        let index = Self.firstSection(sections, at: frame)
        guard index < sections.count, sections[index].frames.lowerBound <= frame + Self.fps / 3 else { return nil }
        return max(frame, sections[index].frames.lowerBound)
    }

    private func stillMatches(_ section: Section, at frame: Int) -> Bool {
        let index = Self.firstSection(sections, at: frame)
        guard index < sections.count, sections[index].frames.contains(frame) else { return false }
        return sections[index].key == section.key && sections[index].origin == section.origin
    }

    /// Keep the display-link reader and any matching predecoded frames alive
    /// across appends. A revision also wakes the worker if a cut was added
    /// while the playhead was stationary at the old edge.
    func update(_ pieces: [TimelinePreviewPiece]) {
        let sorted = pieces.flatMap { piece in
            piece.ranges.map { Section(frames: $0, key: piece.key.id, file: piece.file,
                                       drawsSubtitle: piece.key.layout.monitor?.localFirst != nil) }
        }.sorted { $0.frames.lowerBound < $1.frames.lowerBound }
        var updated: [Section] = []
        for section in sorted {
            let first = max(updated.last?.frames.upperBound ?? 0, section.frames.lowerBound)
            if first < section.frames.upperBound {
                updated.append(Section(frames: first..<section.frames.upperBound, key: section.key,
                                       file: section.file, drawsSubtitle: section.drawsSubtitle))
            }
        }
        var launch = false
        lock.withLock {
            guard !invalid else { return }
            revision &+= 1
            let previous = sections
            sections = updated
            pictures = pictures.filter { frame, _ in
                let index = Self.firstSection(previous, at: frame)
                return index < previous.count && stillMatches(previous[index], at: frame)
            }
            let wasReading = requested != nil
            requested = lastFrame.flatMap(target)
            if (wasReading || requested != nil), !running {
                running = true
                launch = true
            }
        }
        if launch { Task.detached(priority: .userInitiated) { await self.fill() } }
    }

    func invalidate() {
        lock.withLock {
            invalid = true
            pictures.removeAll()
        }
    }

    func prime(at time: Double) { _ = picture(at: time) }
    func sample(at time: Double) -> CVPixelBuffer? { picture(at: time)?.buffer }

    func picture(at time: Double) -> Picture? {
        guard time.isFinite, time >= 0, time < 86_400 else { return nil }
        let frame = Int(floor(time * Double(Self.fps) + 1e-7))
        var launch = false
        let picture: Picture? = lock.withLock {
            guard !invalid else { return nil }
            lastFrame = frame
            let next = target(for: frame)
            if next != requested {
                requested = next
                if next == nil { pictures.removeAll() }
                if !running {
                    running = true
                    launch = true
                }
            }
            return pictures[frame]
        }
        if launch { Task.detached(priority: .userInitiated) { await self.fill() } }
        return picture
    }

    private final class Decoder {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let url: URL
        let origin: Int
        var next: Int

        init(file: PreparedVideoFile, start: Int) async throws {
            guard file.isIntact else { throw CocoaError(.fileReadUnknown) }
            let asset = AVURLAsset(url: file.url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CocoaError(.fileReadUnknown) }
            reader.add(output)
            let offset = start - file.span.firstFrame + file.storedFirstFrame
            reader.timeRange = CMTimeRange(start: CMTime(value: Int64(offset), timescale: CMTimeScale(fps)),
                                           duration: .positiveInfinity)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            self.reader = reader
            self.output = output
            url = file.url
            origin = file.span.firstFrame - file.storedFirstFrame
            next = start
        }

        func read(at frame: Int) -> CVPixelBuffer? {
            while next <= frame, let sample = output.copyNextSampleBuffer() {
                let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard seconds.isFinite, abs(seconds) < 86_400 else { break }
                let index = origin + Int((seconds * Double(fps)).rounded())
                next = index + 1
                if index == frame { return CMSampleBufferGetImageBuffer(sample) }
            }
            return nil
        }
        deinit { reader.cancelReading() }
    }

    /// Convert on the read-ahead worker. A late or unavailable Metal surface
    /// falls back to the decoded video buffer, with the same colour contract.
    private final class DisplayPool {
        private let profile: CoreImageFrameColorProfile
        private let context: CIContext
        private let pool: CVPixelBufferPool

        init?(_ buffer: CVPixelBuffer) {
            guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue(),
                  let profile = try? CoreImageFrameColorProfile(contract: .sdrDesktop) else { return nil }
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: CVPixelBufferGetWidth(buffer),
                kCVPixelBufferHeightKey as String: CVPixelBufferGetHeight(buffer),
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
                  let pool else { return nil }
            self.pool = pool
            self.profile = profile
            context = profile.makeMetalContext(commandQueue: queue, cacheIntermediates: false)
        }

        func convert(_ source: CVPixelBuffer) -> CVPixelBuffer? {
            var target: CVPixelBuffer?
            let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: ahead + 5]
            guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits as CFDictionary, &target)
                    == kCVReturnSuccess, let target,
                  CVPixelBufferGetWidth(source) == CVPixelBufferGetWidth(target),
                  CVPixelBufferGetHeight(source) == CVPixelBufferGetHeight(target) else { return nil }
            let image = CIImage(cvPixelBuffer: source)
            context.render(image, to: target, bounds: image.extent, colorSpace: profile.outputColorSpace)
            CVBufferSetAttachment(target, kCVImageBufferCGColorSpaceKey, profile.outputColorSpace, .shouldPropagate)
            return target
        }
    }

    // Ownership passes to the next worker only after running is reset under
    // the lock. Never wait for AVFoundation or Metal on the display queue.
    private var decoder: Decoder?
    private var displayPool: DisplayPool?
    private func fill() async {
        var done: Request?
        var retired: Decoder?
        defer { withExtendedLifetime(retired) {} }
        while let work = lock.withLock({ () -> (Request, [Section])? in
            guard let wanted = requested, !invalid else {
                // Release the reader on this worker, outside the display lock.
                retired = decoder
                decoder = nil
                running = false
                return nil
            }
            let request = Request(first: wanted, revision: revision)
            guard request != done else {
                running = false
                return nil
            }
            pictures = pictures.filter { $0.key >= wanted - 1 && $0.key <= wanted + Self.ahead }
            return (request, sections)
        }) {
            let (request, current) = work
            let frame = request.first
            done = request
            let first = Self.firstSection(current, at: frame)
            sectionsLoop: for section in current[first...] {
                if section.frames.lowerBound > frame + Self.ahead { break }
                let start = max(frame, section.frames.lowerBound)
                let end = min(section.frames.upperBound, frame + Self.ahead + 1)
                for index in start..<end {
                    let action = lock.withLock { () -> Int in
                        if invalid || requested != frame || revision != request.revision { return -1 }
                        return pictures[index] == nil ? 1 : 0
                    }
                    if action < 0 { break sectionsLoop }
                    if action == 0 { continue }
                    let file = section.file
                    let distance = index - (decoder?.next ?? index)
                    if decoder?.url != file.url || decoder?.origin != section.origin
                        || distance < 0 || distance > Self.fps / 3 {
                        decoder = try? await Decoder(file: file, start: index)
                    }
                    guard let buffer = decoder?.read(at: index) else {
                        decoder = nil
                        break
                    }
                    if displayPool == nil { displayPool = DisplayPool(buffer) }
                    let ready = displayPool?.convert(buffer) ?? buffer
                    lock.withLock {
                        if !invalid, let requested, index >= requested - 1, index <= requested + Self.ahead,
                           revision == request.revision || stillMatches(section, at: index) {
                            pictures[index] = Picture(buffer: ready, drawsSubtitle: section.drawsSubtitle)
                        }
                    }
                }
            }
        }
    }
}
