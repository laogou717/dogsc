import CoreImage
import Foundation
import RecorderCore

/// A verified, independently seekable page. Every WebKit instance
/// has one outstanding seek/snapshot at most. The caller still consumes the
/// exact frame it asked for, in the writer's order, across file boundaries.
@MainActor
final class TimelineMotionQueue {
    enum Activity { case idle, playing, cachedPlayback, interacting }
    typealias Load = @MainActor @Sendable () -> Activity

    struct Page: Equatable, Sendable {
        let path: String
        let properties: [String: AnimationPropertyValue]
        let size: CGSize
        let edits: [String: MotionElementEdit]
    }

    /// A hint for the next contiguous local ticks, never the time source.
    /// The scene evaluator's actual clock and viewport win on every request.
    struct Run: Sendable {
        let rate: Int
        let frames: Range<Int>

        init?(localTime: Double, rate: Int, playbackRate: Double, remaining: Double, count: Int) {
            guard playbackRate == 1, rate > 0, count > 0, remaining > 0,
                  let first = Int(exactly: floor(localTime * Double(rate) + 1e-6)), first >= 0,
                  first <= Int.max - count else { return nil }
            let length = min(Double(count), ceil(remaining * Double(rate) - 1e-7))
            guard let length = Int(exactly: length), length > 0 else { return nil }
            self.rate = rate
            frames = first..<(first + length)
        }
    }

    private let activity: Load
    private let lanes: Int
    private let page: Page
    private let rate: Int
    private let cache: PreparedMotionCache?
    private let document: PreparedMotionDocument?
    private var decoding = 0
    private var restoring = false
    private static let active = NSHashTable<TimelineMotionQueue>.weakObjects()
    private var reference: HTMLMotionReference?
    private var renderers: [HTMLMotionRenderer] = []
    private var available: [HTMLMotionRenderer] = []
    private var pending: [Int: Task<HTMLMotionCapture?, Never>] = [:]
    private var first: Int
    private var next: Int
    private let end: Int
    private var closed = false

    static func capacity(cores: Int, memory: UInt64, size: CGSize) -> Int {
        let gb = memory / (1 << 30)
        let hardware = min(6, max(1, cores / 2), gb >= 32 ? 6 : gb >= 16 ? 4 : 2)
        // At most two snapshots per lane, plus WebKit's own backing stores.
        // An inset with a very large source aspect can exceed the HD canvas.
        let pixels = max(size.width * size.height, 1)
        let pixelBudget = Double(min(memory / 1024, 60_000_000))
        return min(hardware, max(1, Int(pixelBudget / pixels)))
    }

    init(page: Page, frames: Range<Int>, rate: Int = TimelinePreviewRange.fps,
         cache: PreparedMotionCache? = nil, document: PreparedMotionDocument? = nil, activity: @escaping Load) {
        self.page = page
        self.rate = rate
        self.cache = cache
        self.document = document
        self.activity = activity
        first = frames.lowerBound
        next = frames.lowerBound
        end = frames.upperBound
        let system = ProcessInfo.processInfo
        lanes = min(frames.count, Self.capacity(cores: system.activeProcessorCount,
                                               memory: system.physicalMemory, size: page.size))
        Self.active.add(self)
    }

    private var limit: Int {
        let mode = activity()
        guard mode != .interacting else { return 0 }
        let system = ProcessInfo.processInfo
        if PreparationMemoryPressure.shared.active || system.thermalState == .critical || system.thermalState == .serious {
            return 1
        }
        // A second export writer only borrows lanes while both actually
        // need HTML. Ordinary video on its peer consumes no WebKit slots.
        let budget = system.isLowPowerModeEnabled ? min(lanes, 2) : lanes
        let maximum = max(1, budget / max(Self.active.count, 1))
        return mode == .playing ? max(1, maximum * 2 / 3) : maximum
    }

    func schedule(demand: Bool = false) {
        guard !closed else { return }
        // Only a frame already requested by the writer may finish when a
        // transport change revokes the idle lease. Do not refill on completion.
        let capacity = max(demand ? 1 : 0, limit)
        if PreparationMemoryPressure.shared.active {
            while renderers.count > capacity, let idle = available.popLast() {
                renderers.removeAll { $0 === idle }
                idle.close()
            }
        }
        while next < end, next - first < capacity * 2, !restoring || next - first < 4, decoding < 2,
              renderers.count - available.count + decoding < capacity {
            let frame = next
            if let document, let cached = cache?.lookup(.init(source: document.source, rate: rate, frame: frame)) {
                // Never open a web view on a hit. Bound scratch buffers even
                // if a whole clip can be restored without touching WebKit.
                next += 1
                restoring = true
                decoding += 1
                pending[frame] = Task { @MainActor [weak self] in
                    guard !Task.isCancelled else { return nil }
                    let picture = await Task.detached(priority: .userInitiated) { cached.decode() }.value
                    if let self, !closed {
                        decoding -= 1
                        if picture != nil { schedule() }
                    }
                    return picture
                }
                continue
            }
            restoring = false
            if !(demand && next == first), let cache,
               !cache.canPrefetch(size: page.size, capturing: renderers.count - available.count) { break }
            let renderer: HTMLMotionRenderer
            if let idle = available.popLast() {
                renderer = idle
            } else {
                renderer = HTMLMotionRenderer(tracksFileModifications: false, maxCachedPages: 1,
                                              orderedWindows: false, verifyResources: true)
                renderers.append(renderer)
            }
            next += 1
            pending[frame] = Task { @MainActor [weak self, page, rate, reference, document] in
                guard !Task.isCancelled else { return nil }
                let picture = await renderer.capture(path: page.path, properties: page.properties,
                    time: Double(frame) / Double(rate), pixelSize: page.size, edits: page.edits,
                    preview: false, allowBands: true, reference: reference, allowNativeCanvas: true,
                    document: document?.html)
                if let self, !closed {
                    available.append(renderer)
                    if let picture {
                        // Workers finish at different times. Compress as each
                        // finishes, not in a burst when the writer catches up.
                        if let document {
                            cache?.offer(picture, for: .init(source: document.source, rate: rate, frame: frame))
                        }
                        // An immutable full frame is safe for out-of-order workers.
                        // Never chain patches or reuse a scaled/partial bitmap.
                        if self.reference == nil, let layout = picture.layout,
                           picture.originY == nil, let bitmap = picture.bitmap,
                           CGFloat(bitmap.width) == page.size.width, CGFloat(bitmap.height) == page.size.height {
                            self.reference = HTMLMotionReference(layout: layout, image: CIImage(cgImage: bitmap), opaque: false)
                        }
                        schedule()
                    }
                }
                return picture
            }
        }
    }

    func accepts(_ page: Page, frame: Int, rate: Int = TimelinePreviewRange.fps) -> Bool {
        !closed && rate == self.rate && frame == first && frame < end && self.page == page
    }

    func take() async -> HTMLMotionCapture? {
        schedule(demand: true)
        guard let task = pending[first] else { return nil }
        let image = await task.value
        guard !closed, !Task.isCancelled, let image else { return nil }
        pending[first] = nil
        first += 1
        if first == end { close() } else { schedule() }
        return image
    }

    func close() {
        guard !closed else { return }
        closed = true
        Self.active.remove(self)
        for task in pending.values { task.cancel() }
        pending.removeAll()
        reference = nil
        renderers.forEach { $0.close() }
        renderers.removeAll()
        available.removeAll()
    }
}
