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
    private let cache: MotionReplayCache
    private var surfaces = MotionPreviewSurfaces()
    private var reference: HTMLMotionReference?
    private var referenceFrame = 0

    init(cache: MotionReplayCache) { self.cache = cache }

    private var renderers = [PreviewWebSurface(), PreviewWebSurface()]
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var inFlight = Set<Int>()
    private var content: Content?
    private var frames: [Int: PreparedMotionFrame] = [:]
    private var lastImage: PreparedMotionFrame?
    private var lastImageFrame: Int?
    private var wanted = 0
    private var budget = 0
    private var largestRaster = 0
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


    func reset(keepingPages: Bool = false) {
        cancelRequests()
        // A returning scrub needs only one initialized WebKit page.
        for index in renderers.indices.dropFirst(keepingPages ? 1 : 0) {
            let retired = renderers[index]
            renderers[index] = PreviewWebSurface()
            Task { @MainActor in retired.close() }
        }
        onFramesChanged = nil
        content = nil
        surfaces = MotionPreviewSurfaces()
        frames.removeAll()
        lastImage = nil
        lastImageFrame = nil
        failedFrames.removeAll()
        didChange = nil
        revisionCheckedAt = -.infinity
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
               memoryBudget: Int, prewarming: Bool = false, idleEnd: TimeInterval? = nil,
               didChange: @escaping () -> Void) -> CIImage? {
        let now = ProcessInfo.processInfo.systemUptime
        if content?.path != path || now - revisionCheckedAt > 0.5 {
            modified = (try? URL(fileURLWithPath: path).resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            revisionCheckedAt = now
        }
        let next = Content(path: path, properties: properties, edits: edits,
                           size: size, modified: modified)
        if content != next {
            let previous = content?.path == path ? lastImage : nil
            cancelRequests()
            frames.removeAll()
            failedFrames.removeAll()
            content = next
            largestRaster = 0
            lastImage = previous
            lastImageFrame = nil
        }
        self.prewarming = prewarming
        self.didChange = didChange
        // Integer IDs avoid rounding misses between adjacent cached frames.
        wanted = Int((max(time, 0) * Self.frameRate + 1e-6).rounded(.down))
        guard !sourceIsMissing else { return nil }
        budget = memoryBudget
        updateFrameLimit(size: size)
        trim()
        if let idleEnd, idleEnd.isFinite, idleEnd > time, frameLimit > 1 || prewarming {
            // At most 1.5 s of the selected animation, or 0.2 s at an
            // upcoming cut. These share the replay cache's byte limit.
            let limit = prewarming ? 12 : 90
            let end = min(Double(wanted + limit), idleEnd * Self.frameRate)
            scheduleIdle(wanted..<max(wanted, Int(ceil(end - 1e-6))))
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

    // A full-screen canvas may have far fewer source pixels than the output.
    // Spend only this layer's allowance. Keep single-frame seeks and prewarm
    // single-frame, and shrink the window if the page starts drawing DOM.
    private func updateFrameLimit(size: CGSize) {
        let outputBytes = max(1, Int((size.width * size.height * 4).rounded(.up)))
        let cost = largestRaster > 0 ? largestRaster : outputBytes
        // Prewarm, pointer and covered samples request exactly one output.
        // A smaller measured allocation can still fit multiple native frames.
        frameLimit = prewarming || budget == outputBytes ? 1 : max(1, min(12, budget / cost))
    }

    private func trim() {
        let range = frameRange
        frames = frames.filter { range.contains($0.key) }
        failedFrames = failedFrames.filter { range.contains($0) }
    }

    private var frameRange: ClosedRange<Int> {
        // lastImage already bridges late frames. With two slots the second
        // must contain the next frame, never just a duplicate of the past.
        let previous = frameLimit >= 4 && wanted > 0 ? 1 : 0
        return (wanted - previous)...(wanted + frameLimit - previous - 1)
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
        if prewarming { return .prewarm }
        return frame == wanted ? .visible : .next
    }

    private var nextRequest: Int? {
        guard content != nil, !sourceIsMissing, tasks.count < min(frameLimit, renderers.count) else { return nil }
        if let frame = (wanted...frameRange.upperBound).first(where: {
            frames[$0] == nil && !inFlight.contains($0) && !failedFrames.contains($0)
        }) { return frame }
        // Idle work must yield independent replay images. Don't repeatedly
        // capture 5K pages that cannot enter the cache, even if playback
        // itself is using small replacement rectangles.
        guard tasks.isEmpty, failedFrames.isEmpty, frameLimit > 1 || prewarming,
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
        guard let content, let frame = nextRequest,
              let available = renderers.indices.first(where: { tasks[$0] == nil }) else {
            completion()
            return
        }
        // Prewarm's first snapshot initialized page zero. Use the second
        // page for its compressed tail so a cut never has to start both.
        let idle = frame > frameRange.upperBound
        let worker = prewarming && idle ? renderers.count - 1 : available
        let token = generation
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
                    let picture = await renderer.snapshot(content, frame: frame)
                    if !Task.isCancelled, self?.idleRange == range {
                        if let bitmap = picture?.bitmap {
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
        let mayWrite = frameLimit > 1 || prewarming
        let reference = self.reference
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
            var changed = false
            if let (image, updated) = result {
                if let updated {
                    self.reference = updated
                    self.referenceFrame = frame
                }
                if image.rasterBytes > self.largestRaster {
                    self.largestRaster = image.rasterBytes
                    self.updateFrameLimit(size: content.size)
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
}

/// One entry per preview buffer. Pick the frame only when admitted so a
/// scrub or promotion from prewarm supersedes any queued snapshot.
@MotionPreparationActor
private final class HTMLPreviewScheduler {
    enum Priority: Int {
        case visible, next, prewarm, idle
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
        while running < 4 {
            waiting.removeAll { $0.requestPriority == nil }
            var best: (index: Int, priority: Priority)?
            for (index, buffer) in waiting.enumerated() {
                guard let priority = buffer.requestPriority,
                      priority == .visible || speculative < 2,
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
