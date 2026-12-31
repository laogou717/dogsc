import Compression
import CoreGraphics
import CryptoKit
import Foundation
import MotionPixels
import RecorderCore

/// A page's own clock and content, independent of the pixels underneath it.
/// Never infer delivery-quality pixels from a monitor thumbnail or proxy.
struct PreparedMotionSource: Hashable, Sendable {
    let content: MotionReplayCache.Content
    let digest: Data
    let images: [EditorMediaFileVersion]
}

/// Each worker must read exactly the bytes that were fingerprinted. Drop
/// the HTML with the writer rather than keeping it in every cached key.
struct PreparedMotionDocument: Sendable {
    let source: PreparedMotionSource
    let html: String
    let params: [(name: String, value: MotionParam)]

    init?(_ page: TimelineMotionQueue.Page) {
        let url = URL(fileURLWithPath: page.path)
        let file = EditorMediaFileVersion(url: url)
        guard let modified = file.modificationDate,
              let data = try? Data(contentsOf: url), let html = String(data: data, encoding: .utf8),
              file == EditorMediaFileVersion(url: url),
              TimelineMotionMap.supportsSeeking(html), MotionPageResources.classify(html) == .embedded else { return nil }
        let images = page.edits.values.compactMap(\.image).sorted().map { EditorMediaFileVersion(url: ProjectFiles.url($0)) }
        guard images.allSatisfy({ $0.modificationDate != nil }) else { return nil }
        let corrected = TitleSceneAssets.correctedPortraitPage(html, at: url)
        self.html = corrected ?? html
        params = HTMLMotion.declaredParams(in: html)
        source = PreparedMotionSource(content: .init(path: page.path, properties: page.properties, edits: page.edits,
                                                    size: page.size, modified: modified),
                                      digest: Data(SHA256.hash(data: corrected.map { Data($0.utf8) } ?? data)), images: images)
    }
}

/// A patch may only refer to a single, immutable, full WebKit bitmap. Keep
/// it alive for as long as any patch uses it and charge its storage once.
/// A frame with neither bitmap nor reference is known to be transparent.
struct PackedMotionFrame: Sendable {
    private let raster: PackedMotionBitmap?
    private let originX: Int
    private let originY: Int?
    private let reference: HTMLMotionReference?
    let baseCost: Int
    var baseID: ObjectIdentifier? { reference.map { ObjectIdentifier($0.image) } }
    var cost: Int { raster?.cost ?? 0 }

    init?(_ picture: HTMLMotionCapture) {
        if let base = picture.reference {
            guard base.upload == nil, let image = base.image.cgImage else { return nil }
            baseCost = image.bytesPerRow * image.height
        } else {
            guard picture.originX == 0 else { return nil }
            baseCost = 0
        }
        if let bitmap = picture.bitmap {
            guard let packed = PackedMotionBitmap(bitmap) else { return nil }
            raster = packed
        } else {
            raster = nil
        }
        reference = picture.reference
        originX = picture.originX
        originY = picture.originY
    }

    func decode() -> HTMLMotionCapture? {
        let image = raster?.decode()
        guard image != nil || raster == nil else { return nil }
        return HTMLMotionCapture(bitmap: image, originY: originY, originX: originX, reference: reference)
    }
}

/// Preserve the complete row, including WebKit's stride and premultiplied alpha.
private struct PackedMotionBitmap: Sendable {
    private let width, height, count: Int
    private let bitsPerComponent: Int
    private let colorSpace: CGColorSpace
    private let format: CGBitmapInfo
    private let interpolate: Bool
    private let intent: CGColorRenderingIntent
    private let planes: Bool
    private let bytes: Data
    var cost: Int { bytes.count }

    init?(_ bitmap: CGImage) {
        // WebKit can return 16-bit components and an unnamed RGB space for
        // fractional overlay sizes. Keep the original representation intact.
        guard let space = bitmap.colorSpace, space.model == .rgb, !bitmap.isMask, bitmap.decode == nil,
              bitmap.bitsPerComponent == 8 || bitmap.bitsPerComponent == 16,
              bitmap.bitsPerPixel == bitmap.bitsPerComponent * 4,
              bitmap.bytesPerRow >= bitmap.width * bitmap.bitsPerPixel / 8 else { return nil }
        bitsPerComponent = bitmap.bitsPerComponent
        colorSpace = space
        format = bitmap.bitmapInfo
        interpolate = bitmap.shouldInterpolate
        intent = bitmap.renderingIntent
        let size = bitmap.bytesPerRow * bitmap.height
        guard size > 0, size <= 64 << 20, let data = bitmap.dataProvider?.data,
              CFDataGetLength(data) == size, let source = CFDataGetBytePtr(data) else { return nil }
        defer { withExtendedLifetime(data) {} }
        width = bitmap.width
        height = bitmap.height
        count = size

        func compress(_ start: UnsafePointer<UInt8>, capacity: Int) -> Data? {
            let output = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { output.deallocate() }
            let written = compression_encode_buffer(output, capacity, start, size, nil, COMPRESSION_LZ4)
            return written > 0 ? Data(bytes: output, count: written) : nil
        }
        // Flat overlays usually fit in the first few hundred KiB. Give up
        // early on noisy full-screen gradients and group like bits instead.
        if let packed = compress(source, capacity: min(1 << 20, max(4096, size / 16))) {
            bytes = packed
            planes = false
        } else {
            let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            defer { scratch.deallocate() }
            DogSCMotionBitPlanes(scratch, source, size, false)
            guard let packed = compress(scratch, capacity: max(4096, size / 2)) else { return nil }
            bytes = packed
            planes = true
        }
    }

    func decode() -> CGImage? {
        var pixels = Data(count: count)
        let valid = pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let out = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let destination = planes ? UnsafeMutablePointer<UInt8>.allocate(capacity: count) : out
            defer { if planes { destination.deallocate() } }
            let decoded = bytes.withUnsafeBytes { input -> Int in
                guard let start = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(destination, count, start, bytes.count, nil, COMPRESSION_LZ4)
            }
            guard decoded == count else { return false }
            if planes { DogSCMotionBitPlanes(out, destination, count, true) }
            return true
        }
        guard valid, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: bitsPerComponent,
            bitsPerPixel: bitsPerComponent * 4, bytesPerRow: count / height, space: colorSpace,
            bitmapInfo: format, provider: provider, decode: nil, shouldInterpolate: interpolate, intent: intent)
    }
}

/// Lives with a single editor's prepared video cache, across revisions and
/// interrupted exports. No files, no change to the persistent movie quota.
@MainActor
final class PreparedMotionCache {
    struct Key: Hashable, Sendable {
        let source: PreparedMotionSource
        let rate: Int
        let frame: Int
    }

    // The dictionary owns every entry. Weak links keep eviction constant
    // time without cycles or sorting thousands of keys on the UI thread.
    private final class Entry {
        let key: Key
        let frame: PackedMotionFrame
        weak var older: Entry?
        weak var newer: Entry?
        init(_ key: Key, _ frame: PackedMotionFrame) {
            self.key = key
            self.frame = frame
        }
    }

    private var entries: [Key: Entry] = [:]
    private var oldest: Entry?
    private var newest: Entry?
    private var references: [ObjectIdentifier: Int] = [:]
    private var observing = false
    private var writing = Set<Key>()
    private var pending: [(Key, HTMLMotionCapture, Int)] = []
    private var queuedBytes = 0
    private var running = 0
    private var generation: UInt64 = 0
    private let limit: Int
    private var writeBudget: Int { min(384 << 20, max(64 << 20, limit / 4)) }
    private(set) var retainedBytes = 0
    private(set) var hits = 0
    var pendingWrites: Int { writing.count }
    var count: Int { entries.count }

    nonisolated init(limit: Int = min(2 << 30, Int(ProcessInfo.processInfo.physicalMemory / 48))) {
        self.limit = max(limit, 0)
    }

    func removeAll() {
        generation &+= 1
        entries.removeAll()
        oldest = nil
        newest = nil
        references.removeAll()
        retainedBytes = 0
        for (key, _, size) in pending {
            writing.remove(key)
            queuedBytes -= size
        }
        pending.removeAll()
    }

    // Cheap scheduling hint for a playback pass. The writer rechecks the
    // digest, local tick, edits and exact viewport before using each frame.
    func coverage(rate: Int) -> [String: IndexSet] {
        var result = [String: IndexSet]()
        for key in entries.keys where key.rate == rate {
            result[key.source.content.path, default: IndexSet()].insert(key.frame)
        }
        return result
    }

    func lookup(_ key: Key) -> PackedMotionFrame? {
        guard !PreparationMemoryPressure.shared.active, let entry = entries[key] else { return nil }
        touch(entry)
        hits += 1
        return entry.frame
    }

    private func touch(_ entry: Entry) {
        guard newest !== entry else { return }
        if oldest === entry { oldest = entry.newer }
        entry.older?.newer = entry.newer
        entry.newer?.older = entry.older
        entry.older = newest
        entry.newer = nil
        newest?.newer = entry
        newest = entry
        if oldest == nil { oldest = entry }
    }

    // Leave room for outstanding snapshots. The writer's current frame
    // always wins over caching, even when the queue cannot take more work.
    func canPrefetch(size: CGSize, capturing: Int) -> Bool {
        guard limit > 0 else { return true }
        let bytes = size.width * size.height * 4
        return writing.count + capturing < 12 &&
            (bytes > CGFloat(writeBudget) || bytes * CGFloat(capturing + 1) <= CGFloat(writeBudget - queuedBytes))
    }

    func offer(_ picture: HTMLMotionCapture, for key: Key) {
        guard limit > 0, entries[key] == nil else { return }
        let size = picture.bitmap.map { $0.bytesPerRow * $0.height } ?? 0
        // Several web views can finish together. Absorb short bursts without
        // blocking the encoder or allowing an unbounded backlog of 4K images.
        guard !PreparationMemoryPressure.shared.active, writing.count < 12, size <= writeBudget - queuedBytes,
              writing.insert(key).inserted else { return }
        if !observing {
            PreparationMemoryPressure.shared.motionCaches.add(self)
            observing = true
        }
        queuedBytes += size
        pending.append((key, picture, size))
        compressNext()
    }

    private func compressNext() {
        guard running < 2, !pending.isEmpty else { return }
        let (key, picture, size) = pending.removeFirst()
        running += 1
        Task { [weak self, generation] in
            let packed = await Task.detached(priority: .utility) { PackedMotionFrame(picture) }.value
            guard let self else { return }
            defer {
                writing.remove(key)
                queuedBytes -= size
                running -= 1
                compressNext()
            }
            guard self.generation == generation, !PreparationMemoryPressure.shared.active, let packed else { return }
            insert(packed, for: key)
        }
    }

    private func insert(_ frame: PackedMotionFrame, for key: Key) {
        guard frame.cost + frame.baseCost <= limit else { return }
        // Count an incoming reference before evicting its siblings. The last
        // sibling leaving cannot accidentally free the incoming frame's base.
        if let id = frame.baseID {
            if references[id] == nil { retainedBytes += frame.baseCost }
            references[id, default: 0] += 1
        }
        retainedBytes += frame.cost
        while (retainedBytes > limit || entries.count >= 4096), let entry = oldest {
            oldest = entry.newer
            oldest?.older = nil
            if newest === entry { newest = nil }
            entries[entry.key] = nil
            retainedBytes -= entry.frame.cost
            if let id = entry.frame.baseID {
                references[id]? -= 1
                if references[id] == 0 {
                    references[id] = nil
                    retainedBytes -= entry.frame.baseCost
                }
            }
        }
        let entry = Entry(key, frame)
        entries[key] = entry
        touch(entry)
    }
}
