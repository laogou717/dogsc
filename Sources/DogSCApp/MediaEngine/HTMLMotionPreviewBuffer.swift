import AppKit
import CoreImage
import RecorderCore

struct PreparedMotionFrame: Sendable {
    let image: CIImage
    let rasterWidth: Int
    let rasterBytes: Int
    let preparationMS: Double
    let replay: Bool
    let opaque: Bool
    var playbackOnly = false

    func playbackFrame(fittedTo output: CGSize) -> Self {
        guard let fitted = HTMLMotionRenderer.fitted(image, to: output) else { return self }
        return Self(image: fitted, rasterWidth: rasterWidth, rasterBytes: rasterBytes,
                    preparationMS: preparationMS, replay: replay, opaque: opaque, playbackOnly: true)
    }
}

/// Cache hits, frame selection and publication do not wait for AppKit.
/// Only the web surface itself needs to cross to the main actor.
@globalActor
actor MotionPreparationActor {
    static let shared = MotionPreparationActor()
}

@MainActor
private final class PreviewWebSurface {
    private var renderer: HTMLMotionRenderer?

    nonisolated init() {}

    func snapshot(_ content: MotionReplayCache.Content, frame: Int,
                  reference: HTMLMotionReference? = nil) async -> HTMLMotionCapture? {
        guard !Task.isCancelled else { return nil }
        let renderer = self.renderer ?? HTMLMotionRenderer(idleSurfaceSource: .shared, orderedWindows: false)
        self.renderer = renderer
        return await renderer.capture(path: content.path, properties: content.properties,
            time: Double(frame) / HTMLMotionPreviewBuffer.frameRate,
            pixelSize: content.size, edits: content.edits, preview: true, allowBands: true, reference: reference)
    }

    func close() {
        renderer?.close()
        renderer = nil
    }
}

/// View-owned HTML lookahead. Independent pages allow snapshot IPC/painting to
/// overlap without seeking a page while its previous frame is being captured.
/// Export renders its exact requested frames in its own session.
@MotionPreparationActor
final class HTMLMotionPreviewBuffer {
    nonisolated static let frameRate = Double(PreviewAnimationCadence.framesPerSecond)

    private typealias Content = MotionReplayCache.Content
    private var cache: MotionReplayCache
    private var surfaces = MotionPreviewSurfaces()
    private var reference: HTMLMotionReference?
    private var referenceFrame = 0

    init(cache: MotionReplayCache) { self.cache = cache }

    // A drag or a new main-track opening can prime one short prefix.
    // Library hovering and selection changes never start another preview.
    private(set) static var lifted: HTMLMotionPreviewBuffer?

    static func prepareDrag(path: String, start: TimeInterval, aspect: CGSize) {
        lifted?.reset()
        lifted = nil
        prime(path: path, start: start, aspect: aspect, properties: [:], edits: [:])
    }

    /// Overlap the first HTML navigation with AVFoundation preparation on
    /// open or insertion. A user-initiated drag already owns this slot.
    static func prepareOpening(_ clip: RecordingSegment, at time: TimeInterval, root: URL?, aspect: CGSize) {
        guard lifted == nil, time >= 0, time < clip.outputDuration,
              let media = clip.media, let path = media.motionPath else { return }
        let file = path.hasPrefix("/") ? path : root?.appendingPathComponent(path).path
        guard let file else { return }
        prime(path: file, start: clip.sourceStart + time * clip.playbackRate, aspect: aspect, end: clip.sourceEnd,
              properties: media.properties, edits: media.elementEdits)
    }

    private static func prime(path: String, start: TimeInterval, aspect: CGSize, end: Double = .infinity,
                              properties: [String: AnimationPropertyValue], edits: [String: MotionElementEdit]) {
        guard !Task.isCancelled, start.isFinite, start >= 0, aspect.width.isFinite, aspect.height.isFinite,
              aspect.width > 0, aspect.height > 0, HTMLMotion.isHTMLMotion(path),
              PreviewMotionBudget.canPrefetch(thermalState: ProcessInfo.processInfo.thermalState,
                                              lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled),
              let html = try? String(contentsOfFile: path, encoding: .utf8),
              let length = HTMLMotion.declaredDuration(in: html), min(end, length) > start,
              let run = PreviewMotionRun(end: min(length, end, start + 0.4), playing: true) else { return }
        let size = HTMLMotionRenderer.viewport(for: aspect)
        guard size.width * size.height <= 3_000_000 else { return }
        let buffer = HTMLMotionPreviewBuffer(cache: MotionReplayCache(limit: 160 * 1_024 * 1_024))
        lifted = buffer
        _ = buffer.image(path: path, properties: properties, edits: edits, time: start, size: size,
                         memoryBudget: 64 * 1_024 * 1_024, run: run, didChange: {})
        Task { [weak buffer] in
            try? await Task.sleep(for: .seconds(3))
            guard let buffer, lifted === buffer else { return }
            lifted = nil
            buffer.reset()
        }
    }

    static func forPreview(path: String, cache: MotionReplayCache) -> HTMLMotionPreviewBuffer {
        guard let buffer = lifted, buffer.content?.path == path else { return .init(cache: cache) }
        lifted = nil
        // Keep the prepared pixels, but use the receiving engine's shared
        // allowance. image() rechecks file revision, size, edits and time.
        buffer.releaseStream()
        buffer.cache = cache
        buffer.revisionCheckedAt = -.infinity
        buffer.run = nil
        buffer.adoptingPrefix = true
        return buffer
    }

    // The extra surfaces have no WebKit view until a slow clip actually
    // needs one. All surfaces are independent; a seek never races a capture.
    private var renderers = (0..<PreviewMotionPace.workerLimit).map { _ in PreviewWebSurface() }
    private var warmedWorkers = Set<Int>()
    private var pace = PreviewMotionPace()
    private var run: PreviewMotionRun?
    private var advancing = false
    private var extraFrames = 0
    private var releaseDelay: Task<Void, Never>?
    // At most one recently ended clip keeps its helper pages for a quick
    // replay. No uncompressed frames or outstanding seeks are parked.
    private static weak var parked: HTMLMotionPreviewBuffer?
    private var startFrame = 0
    private var leadFrames = 0
    private var adoptingPrefix = false
    private var hasEmbeddedPicture = false
    private var streamSize: CGSize?
    private var initialPages: Int {
        // Overlap image decodes on first load, including after an insert.
        guard run != nil, !prewarming, hasEmbeddedPicture else { return 2 }
        return PreviewMotionPace.workerLimit
    }

    /// A drag, a reopened project and an assistant insertion share one
    /// entry point. Inspect only a bounded prefix, once per file revision.
    private static func embedsLargePicture(_ url: URL) -> Bool {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes >= 256 * 1_024,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 384 * 1_024) else { return false }
        // A tiny inline icon in a large script should not reduce text quality.
        let token = Data("data:image/".utf8), minimum = 128 * 1_024
        let delimiters = Set("\"')<\u{60} \n\r\t".utf8)
        var offset = 0
        while offset + minimum <= prefix.count,
              let found = prefix.range(of: token, in: offset..<prefix.count) {
            offset = found.upperBound
            guard offset + minimum <= prefix.count else { break }
            let payload = prefix[offset..<(offset + minimum)]
            if !payload.contains(where: delimiters.contains) { return true }
        }
        return false
    }

    private func requiresOriginal(_ frame: Int) -> Bool {
        frame == wanted && !prewarming && run?.playing != true
    }

    private var workerCount: Int {
        guard extraFrames > 0, pace.needsExtendedBuffer else { return initialPages }
        // At a cut, the previous scene's average says little about the
        // first few frames. Refill the lead before reducing concurrency.
        if frames[wanted + frameLimit / 2] == nil {
            return min(PreviewMotionPace.workerLimit, pace.workers + 1)
        }
        return pace.workers
    }
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var inFlight = Set<Int>()
    private var content: Content?
    private var frames: [Int: PreparedMotionFrame] = [:]
    private var lastImage: PreparedMotionFrame?
    private var lastImageFrame: Int?
    private var wanted = 0
    private var budget = 0
    private var largestRaster = 0
    private var largestPlaybackRaster = 0
    private var frameLimit = 1
    private var prewarming = false
    private var idleDelay: Task<Void, Never>?
    private var idleRange: Range<Int>?
    private var idleNext: Int?
    private var failedFrames = Set<Int>()
    private var generation: UInt64 = 0
    private var didChange: (() -> Void)?
    private var revisionCheckedAt = -Double.infinity
    private var modified = Date.distantPast

    var onFramesChanged: (() -> Void)?
    var preparedFrames: [Int: PreparedMotionFrame] {
        var result = frames
        if let lastImageFrame, let lastImage { result[lastImageFrame] = lastImage }
        return result
    }
    var failedFrameIndices: Set<Int> { failedFrames }
    var sourceIsMissing: Bool { modified == .distantPast }

    deinit { cache.releaseStream(ObjectIdentifier(self)) }

    func reset(keepingPages: Bool = false) {
        cancelRequests()
        releaseStream()
        if keepingPages, releaseDelay != nil {
            if let previous = Self.parked, previous !== self { previous.endParking() }
            Self.parked = self
        } else {
            if Self.parked === self { Self.parked = nil }
            releaseDelay?.cancel()
            releaseDelay = nil
            retireWorkers(keeping: keepingPages ? 1 : 0)
            pace = PreviewMotionPace()
            warmedWorkers.removeAll()
            content = nil
        }
        onFramesChanged = nil
        adoptingPrefix = false
        run = nil
        startFrame = Int.max
        surfaces = MotionPreviewSurfaces()
        frames.removeAll()
        lastImage = nil
        lastImageFrame = nil
        failedFrames.removeAll()
        didChange = nil
        revisionCheckedAt = -.infinity
    }

    private func endParking() {
        Self.parked = nil
        releaseDelay?.cancel()
        releaseDelay = nil
        retireWorkers(keeping: 1)
    }

    private func retireWorkers(keeping count: Int) {
        for index in renderers.indices.dropFirst(count) {
            let retired = renderers[index]
            renderers[index] = PreviewWebSurface()
            warmedWorkers.remove(index)
            Task { @MainActor in retired.close() }
        }
    }

    private func releaseStream() {
        guard extraFrames > 0 else { return }
        cache.releaseStream(ObjectIdentifier(self))
        extraFrames = 0
        leadFrames = 0
        // Let CoreVideo release surplus buffers, even if this clip stays
        // visible in a single-frame edit for the rest of the session.
        surfaces = MotionPreviewSurfaces()
        // A drag can publish many revisions. Avoid repeatedly navigating
        // the same page on mouse-up, but retire it if the load stays low.
        releaseDelay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.extraFrames == 0 else { return }
            if Self.parked === self { self.endParking(); return }
            self.retireWorkers(keeping: 2)
            self.releaseDelay = nil
        }
    }

    private func cancelRequests() {
        scheduleIdle(nil)
        HTMLPreviewScheduler.shared.remove(self)
        reference = nil
        generation &+= 1
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        inFlight.removeAll()
    }

    func image(path: String, properties: [String: AnimationPropertyValue],
               edits: [String: MotionElementEdit], time: Double, size: CGSize,
               memoryBudget: Int, prewarming: Bool = false, run: PreviewMotionRun? = nil,
               didChange: @escaping () -> Void) -> CIImage? {
        if Self.parked === self { Self.parked = nil }
        let now = ProcessInfo.processInfo.systemUptime
        if content?.path != path || now - revisionCheckedAt > 0.5 {
            modified = (try? URL(fileURLWithPath: path).resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            revisionCheckedAt = now
        }
        let next = Content(path: path, properties: properties, edits: edits,
                           size: size, modified: modified)
        let frame = Int((max(time, 0) * Self.frameRate + 1e-6).rounded(.down))
        if adoptingPrefix, hasEmbeddedPicture, let previous = content, let streamSize,
           run != nil, previous.size != size, streamSize != previous.size, streamSize != size,
           previous.path == path, previous.modified == modified, previous.properties == properties,
           previous.edits == edits, previous.size == HTMLMotionRenderer.viewport(for: size),
           streamSize == PreviewMotionPace.playbackSize(for: size) {
            // The primed clip is already seeking these exact playback pixels.
            // Keep its in-flight paints as well as its completed first frames.
            content = next
            frames = frames.filter { $0.value.playbackOnly }.mapValues { $0.playbackFrame(fittedTo: size) }
            lastImage = nil
            lastImageFrame = nil
        }
        adoptingPrefix = false
        if content != next {
            let previous = content?.path == path ? lastImage : nil
            cancelRequests()
            releaseStream()
            // A moved label changes every pixel-cache key, but the same
            // WebKit pages are still loaded and their measured cost is useful.
            if content?.path != path || content?.modified != modified {
                hasEmbeddedPicture = Self.embedsLargePicture(URL(fileURLWithPath: path))
                warmedWorkers.removeAll()
            }
            if content?.size != size || content?.path != path || content?.modified != modified {
                pace = PreviewMotionPace()
                streamSize = hasEmbeddedPicture ? PreviewMotionPace.playbackSize(for: size) : nil
            }
            startFrame = frame
            frames.removeAll()
            failedFrames.removeAll()
            content = next
            largestRaster = 0
            largestPlaybackRaster = 0
            lastImage = previous
            lastImageFrame = nil
        }
        // Only drop overdue requests during continuous forward playback.
        // A fresh seek, pause or edit must request the actual target first.
        advancing = run?.playing == true && !prewarming && self.run?.playing == true
            && !self.prewarming && frame > wanted && frame - wanted < frameLimit && frame > startFrame
        self.prewarming = prewarming
        self.run = run
        self.didChange = didChange
        // Integer IDs avoid rounding misses between adjacent cached frames.
        wanted = frame
        startFrame = min(startFrame, wanted)
        if requiresOriginal(wanted) {
            if frames[wanted]?.playbackOnly == true { frames[wanted] = nil }
            if lastImageFrame == wanted && lastImage?.playbackOnly == true {
                lastImage = nil
                lastImageFrame = nil
            }
        }
        guard !sourceIsMissing else { return nil }
        budget = memoryBudget
        updateFrameLimit(size: size)
        trim()
        if let run, (!run.playing || prewarming), run.endFrame > wanted, frameLimit > 1 || prewarming {
            // Small pages use the compressed tail. Expensive pages fill a
            // rolling window of ready surfaces after the playhead settles.
            let limit = prewarming ? 12 : 90
            scheduleIdle(wanted..<min(wanted + limit, run.endFrame))
        } else {
            scheduleIdle(nil)
        }
        HTMLPreviewScheduler.shared.request(self)
        // Future lookahead must not be shown early. A completed older frame
        // remains usable even after it leaves the small lookahead dictionary.
        if let frame = frames.keys.filter({ $0 <= wanted }).max(),
           let image = frames[frame], shouldPresent(frame) {
            lastImage = image
            lastImageFrame = frame
        }
        return lastImage?.image
    }

    // A full-screen canvas may have fewer source pixels than the output.
    // Keep the exact still in the live allowance. A playback-only frame
    // retains its small upload, not the extent of its lazy CI transform.
    private func updateFrameLimit(size: CGSize) {
        let outputBytes = max(1, Int((size.width * size.height * 4).rounded(.up)))
        let cost = largestRaster > 0 ? largestRaster : outputBytes
        var ordinary = prewarming || budget == outputBytes ? 1 : max(1, min(12, budget / cost))
        var bytes = max(outputBytes, cost)
        var capacity = pace.capacity
        if run != nil, let streamSize, streamSize != size {
            // WebKit can return a wide-color still at eight bytes per pixel.
            // Charge for retained originals once, then budget the small
            // playback uploads separately, including padded rows.
            let row = (Int(ceil(streamSize.width)) * 4 + 255) / 256 * 256
            bytes = max(largestPlaybackRaster, row * (Int(ceil(streamSize.height)) + 1))
            if !prewarming {
                ordinary = PreviewMotionBudget.mixedFrameCount(budget: budget, originalBytes: cost,
                    originals: frames.values.count(where: { !$0.playbackOnly }), playbackBytes: bytes)
                // Even one full-size still may exhaust its live allowance.
                // Use the bounded replay pool to start measuring paints.
                capacity = max(capacity, initialPages * 2)
            }
        } else if ordinary == 1 && !prewarming {
            capacity = 0
        }
        if let run, capacity > ordinary, bytes <= cache.maximumFrameBytes {
            let count = min(capacity - ordinary, max(0, run.endFrame - startFrame - ordinary))
            let granted = cache.reserveStream(ObjectIdentifier(self), frames: count, frameBytes: bytes)
            if granted > 0 {
                releaseDelay?.cancel()
                releaseDelay = nil
                if granted != extraFrames {
                    surfaces = MotionPreviewSurfaces(frameLimit: ordinary + granted)
                }
                extraFrames = granted
            } else { releaseStream() }
        } else {
            releaseStream()
        }
        // Keep a short prefix for an immediate replay. The rest follows the
        // clock and is filled even while the earlier frames are being read.
        leadFrames = pace.overBudget ? 0 : extraFrames / 2
        let pinned = min(leadFrames, max(0, wanted - startFrame - 1))
        frameLimit = ordinary + extraFrames - pinned
    }

    private func trim() {
        let range = frameRange
        let lead = startFrame..<(startFrame + leadFrames)
        frames = frames.filter { range.contains($0.key) || lead.contains($0.key) }
        failedFrames = failedFrames.filter { range.contains($0) }
    }

    private var frameRange: ClosedRange<Int> {
        // lastImage already bridges late frames. With two slots the second
        // must contain the next frame, never just a duplicate of the past.
        let previous = frameLimit >= 4 && wanted > 0 ? 1 : 0
        let last = wanted + frameLimit - previous - 1
        let stop = run.map { max(wanted, $0.endFrame - 1) } ?? last
        return (wanted - previous)...min(last, stop)
    }

    private func shouldPresent(_ frame: Int) -> Bool {
        guard frame <= wanted else { return false }
        // Two workers can finish out of order. Never rewind the displayed
        // animation; a backwards seek may replace its now-future placeholder.
        guard let lastImageFrame else { return true }
        return frame >= lastImageFrame || lastImageFrame > wanted
    }

    // Only compressed pixels survive beyond the normal presentation window.
    // Repeated redraws at the same position cannot re-arm a completed run.
    private func scheduleIdle(_ range: Range<Int>?) {
        guard range != idleRange else { return }
        idleRange = range
        idleNext = nil
        idleDelay?.cancel()
        idleDelay = nil
        guard let range, range.upperBound > frameRange.upperBound + 1 else { return }
        idleDelay = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            self.idleNext = self.frameRange.upperBound + 1
            HTMLPreviewScheduler.shared.request(self)
        }
    }

    fileprivate var requestPriority: HTMLPreviewScheduler.Priority? {
        guard let frame = nextRequest else { return nil }
        if frame > frameRange.upperBound { return .idle }
        if !prewarming && frame == wanted { return .visible }
        if extraFrames > 0 || initialPages > 2 { return .stream }
        if prewarming { return .prewarm }
        return .next
    }

    private var nextRequest: Int? {
        guard content != nil, !sourceIsMissing, tasks.count < min(frameLimit, workerCount) else { return nil }
        let last = frameRange.upperBound
        let offset = advancing && extraFrames > 0
            ? pace.deliveryOffset(rate: run?.rate ?? 1, window: frameLimit) : 0
        if let frame = (min(wanted + offset, last)...last).first(where: {
            frames[$0] == nil && !inFlight.contains($0) && !failedFrames.contains($0)
        }) { return frame }
        // Idle work must yield independent replay images. Don't repeatedly
        // capture 5K pages that cannot enter the cache, even if playback
        // itself is using small replacement rectangles.
        guard extraFrames == 0, tasks.isEmpty, failedFrames.isEmpty, frameLimit > 1 || prewarming,
              largestRaster <= cache.maximumFrameBytes,
              let idleNext, let range = idleRange, range.contains(idleNext) else { return nil }
        return idleNext
    }

    private static func prepare(frame: Int, content: Content, renderer: PreviewWebSurface,
                                cache: MotionReplayCache, surfaces: MotionPreviewSurfaces,
                                mayWrite: Bool, reference: HTMLMotionReference?, refresh: Bool)
        async -> (PreparedMotionFrame, HTMLMotionReference?)? {
        let started = CACurrentMediaTime()
        var captured: HTMLMotionCapture?
        if let hit = cache.lookup(content, frame: frame),
           let bitmap = await Task.detached(priority: .userInitiated, operation: { hit.decode() }).value {
            captured = HTMLMotionCapture(bitmap: bitmap, originY: hit.originY)
        }
        guard !Task.isCancelled else { return nil }
        let replay = captured != nil
        if !replay { captured = await renderer.snapshot(content, frame: frame, reference: reference) }
        guard !Task.isCancelled, let picture = captured else { return nil }
        guard let bitmap = picture.bitmap else {
            guard let image = picture.image(raster: nil, size: content.size) else { return nil }
            let reused = picture.reference
            let width = reused == nil ? 0 : Int(content.size.width)
            return (PreparedMotionFrame(image: image, rasterWidth: width, rasterBytes: width * Int(content.size.height) * 4,
                preparationMS: (CACurrentMediaTime() - started) * 1_000, replay: reused != nil,
                opaque: reused?.opaque ?? false), nil)
        }
        // A patch only makes sense with its reference. Never store it as
        // an independent replay frame or use it as another reference.
        if mayWrite && !replay && picture.reference == nil {
            cache.offer(bitmap, content: content, frame: frame, originY: picture.originY)
        }
        return await Task.detached(priority: .userInitiated) { () -> (PreparedMotionFrame, HTMLMotionReference?)? in
            let checkOpacity = picture.originY == nil || picture.reference?.opaque == true
            // Only materialize when the replacement is large. Copy the
            // original BGRA bytes to avoid color conversion over time.
            if refresh, let base = picture.reference?.upload?.buffer, let layout = picture.layout, let y = picture.originY,
               bitmap.width * bitmap.height > Int(content.size.width * content.size.height) / 12,
               let upload = surfaces.upload(bitmap, checkOpacity: checkOpacity, over: base, x: picture.originX, y: y) {
                let image = upload.image
                let updated = HTMLMotionReference(layout: layout, image: image, opaque: upload.opaque, upload: upload)
                return (PreparedMotionFrame(image: image, rasterWidth: CVPixelBufferGetWidth(upload.buffer),
                    rasterBytes: CVPixelBufferGetBytesPerRow(upload.buffer) * CVPixelBufferGetHeight(upload.buffer),
                    preparationMS: (CACurrentMediaTime() - started) * 1_000, replay: false, opaque: upload.opaque), updated)
            }
            let upload = surfaces.upload(bitmap, checkOpacity: checkOpacity)
            let raster = upload?.image ?? CIImage(cgImage: bitmap)
            guard let image = picture.image(raster: raster, size: content.size) else { return nil }
            let opaque = upload?.opaque ?? (checkOpacity && MotionReplayCache.isOpaque(bitmap))
            let stride = upload.map { CVPixelBufferGetBytesPerRow($0.buffer) } ?? bitmap.bytesPerRow
            let updated = picture.reference == nil ? picture.layout.map {
                HTMLMotionReference(layout: $0, image: image, opaque: opaque, upload: upload)
            } : nil
            return (PreparedMotionFrame(image: image, rasterWidth: bitmap.width,
                rasterBytes: stride * bitmap.height,
                preparationMS: (CACurrentMediaTime() - started) * 1_000, replay: replay, opaque: opaque), updated)
        }.value
    }

    fileprivate func startRequest(completion: @escaping @MotionPreparationActor () -> Void) {
        guard let original = content, let next = nextRequest,
              let available = renderers.indices.first(where: { tasks[$0] == nil }) else {
            completion()
            return
        }
        // Prewarm's first snapshot initialized page zero. Use the second
        // page for its compressed tail so a cut never has to start both.
        let idle = next > frameRange.upperBound
        let worker = prewarming && idle ? 1 : available
        // First navigation can take longer than a dozen ordinary paints.
        // Give new helpers the far end of the window, leaving imminent
        // frames to the loaded pages. Never defer the actual seek target.
        let frame: Int
        if extraFrames > 0, pace.needsExtendedBuffer, next > wanted, worker >= 2, !warmedWorkers.contains(worker) {
            frame = (next...frameRange.upperBound).last(where: {
                frames[$0] == nil && !inFlight.contains($0) && !failedFrames.contains($0)
            }) ?? next
        } else {
            frame = next
        }
        let token = generation
        let outputSize = original.size
        let content: Content = if run != nil, !requiresOriginal(frame), let streamSize, streamSize != outputSize {
            Content(path: original.path, properties: original.properties, edits: original.edits,
                    size: streamSize, modified: original.modified)
        } else { original }
        let playbackOnly = content.size != outputSize
        inFlight.insert(frame)
        let renderer = renderers[worker]
        let cache = self.cache
        if idle {
            let range = idleRange
            idleNext = frame + 1
            tasks[worker] = Task(priority: .utility) { @MotionPreparationActor [weak self] in
                defer { completion() }
                if !Task.isCancelled, self?.idleRange == range,
                   cache.lookup(content, frame: frame) == nil {
                    let started = CACurrentMediaTime()
                    let picture = await renderer.snapshot(content, frame: frame)
                    if !Task.isCancelled, self?.idleRange == range {
                        if let bitmap = picture?.bitmap {
                            self?.observe(worker: worker, milliseconds: (CACurrentMediaTime() - started) * 1000,
                                          size: outputSize)
                            if bitmap.bytesPerRow * bitmap.height > cache.maximumFrameBytes {
                                self?.idleNext = nil
                            } else {
                                cache.offer(bitmap, content: content, frame: frame, originY: picture?.originY)
                            }
                        } else if picture == nil {
                            self?.idleNext = nil
                        }
                    }
                }
                guard let self, !Task.isCancelled, self.generation == token else { return }
                self.tasks[worker] = nil
                self.inFlight.remove(frame)
                HTMLPreviewScheduler.shared.request(self)
            }
            return
        }
        let surfaces = self.surfaces
        // Only the opening needs to survive parking across the cut.
        // Encoding the full stream would evict unrelated seeks.
        let mayWrite = (extraFrames == 0 || frame < startFrame + leadFrames)
            && (frameLimit > 1 || prewarming)
        let reference = playbackOnly ? nil : self.reference
        let refresh = abs(frame - referenceFrame) >= Int(Self.frameRate / 4)
        tasks[worker] = Task { @MotionPreparationActor [weak self] in
            defer { completion() }
            guard !Task.isCancelled else { return }
            let result = await Self.prepare(frame: frame, content: content, renderer: renderer,
                                            cache: cache, surfaces: surfaces, mayWrite: mayWrite,
                                            reference: reference, refresh: refresh)
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.tasks[worker] = nil
            self.inFlight.remove(frame)
            // A pause or precise scrub can overtake a speculative snapshot.
            // Reschedule the requested frame at full size before publishing it.
            if playbackOnly && self.requiresOriginal(frame) {
                HTMLPreviewScheduler.shared.request(self)
                return
            }
            // The preview may have adopted this request from the opening
            // buffer. Fitting is independent of the page's CSS viewport.
            let outputSize = self.content?.size ?? original.size
            var changed = false
            if let (picture, updated) = result {
                if !picture.replay {
                    self.observe(worker: worker, milliseconds: picture.preparationMS, size: outputSize)
                }
                let image = playbackOnly ? picture.playbackFrame(fittedTo: outputSize) : picture
                if !playbackOnly, let updated {
                    self.reference = updated
                    self.referenceFrame = frame
                }
                let largest = playbackOnly ? self.largestPlaybackRaster : self.largestRaster
                if image.rasterBytes > largest {
                    if playbackOnly { self.largestPlaybackRaster = image.rasterBytes }
                    else { self.largestRaster = image.rasterBytes }
                    self.updateFrameLimit(size: outputSize)
                    self.trim()
                }
                if self.frameRange.contains(frame) { self.frames[frame] = image }
                // Late is not invalid: discarding every frame that takes
                // longer than one tick makes an overlay vanish in playback.
                if self.shouldPresent(frame) {
                    self.lastImage = image
                    self.lastImageFrame = frame
                    changed = true
                }
            } else {
                self.failedFrames.insert(frame)
                changed = frame == self.wanted
            }
            self.onFramesChanged?()
            if changed { self.didChange?() }
            HTMLPreviewScheduler.shared.request(self)
        }
    }

    private func observe(worker: Int, milliseconds: Double, size: CGSize) {
        // Ignore the first navigation on each page. A slow font load on an
        // otherwise lightweight title must not fan out into more web views.
        guard warmedWorkers.insert(worker).inserted == false else { return }
        let previous = pace.capacity
        pace.record(milliseconds)
        if pace.overBudget, streamSize == nil {
            streamSize = PreviewMotionPace.playbackSize(for: size)
            updateFrameLimit(size: size)
        } else if pace.capacity != previous {
            updateFrameLimit(size: size)
        }
    }
}

/// One entry per preview buffer. Pick the frame only when admitted so a
/// scrub or promotion from prewarm supersedes any queued snapshot.
@MotionPreparationActor
private final class HTMLPreviewScheduler {
    enum Priority: Int {
        case visible, next, stream, prewarm, idle
        var usesWarmSlot: Bool { self == .prewarm || self == .idle }
    }
    static let shared = HTMLPreviewScheduler()
    private var waiting: [HTMLMotionPreviewBuffer] = []
    private var running = 0
    private var speculative = 0
    private var warming = 0

    func remove(_ buffer: HTMLMotionPreviewBuffer) {
        waiting.removeAll { $0 === buffer }
    }

    func request(_ buffer: HTMLMotionPreviewBuffer) {
        if buffer.requestPriority != nil, !waiting.contains(where: { $0 === buffer }) {
            waiting.append(buffer)
        }
        drain()
    }

    private func drain() {
        // Leave a slot for a new visible request during a seek or edit.
        while running < max(4, PreviewMotionPace.workerLimit + 1) {
            waiting.removeAll { $0.requestPriority == nil }
            var best: (index: Int, priority: Priority)?
            for (index, buffer) in waiting.enumerated() {
                guard let priority = buffer.requestPriority,
                      priority == .visible || speculative < (priority == .stream ? PreviewMotionPace.workerLimit : 2),
                      !priority.usesWarmSlot || warming == 0 else { continue }
                if priority.rawValue < (best?.priority.rawValue ?? Int.max) { best = (index, priority) }
                if priority == .visible { break }
            }
            guard let (index, priority) = best else { return }
            let buffer = waiting.remove(at: index)
            running += 1
            if priority != .visible { speculative += 1 }
            if priority.usesWarmSlot { warming += 1 }
            buffer.startRequest { [self] in
                running -= 1
                if priority != .visible { speculative -= 1 }
                if priority.usesWarmSlot { warming -= 1 }
                drain()
            }
            if buffer.requestPriority != nil { waiting.append(buffer) }
        }
    }
}
