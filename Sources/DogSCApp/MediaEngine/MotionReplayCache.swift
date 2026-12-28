import CoreGraphics
import Foundation
import MotionPixels
import os
import RecorderCore

/// A preview session owns a single bounded store, shared by all its layers.
/// Each second has an independent reference bitmap. Deltas reference only
/// that bitmap, so a random seek never needs to decode a chain of frames.
final class MotionReplayCache: Sendable {
    struct Content: Hashable, Sendable {
        let path: String
        let properties: [String: AnimationPropertyValue]
        let edits: [String: MotionElementEdit]
        let size: CGSize
        let modified: Date

        func hash(into hasher: inout Hasher) {
            // Synthesized equality also checks every property and edit.
            hasher.combine(path)
            hasher.combine(modified)
            hasher.combine(size.width)
            hasher.combine(size.height)
            hasher.combine(properties.count)
            hasher.combine(edits.count)
        }
    }

    private struct Key: Hashable {
        let content: Content
        let second: Int
        init(_ content: Content, _ index: Int) {
            self.content = content
            self.second = index / PreviewAnimationCadence.framesPerSecond
        }
    }

    private struct Reference {
        let width: Int
        let height: Int
        let index: Int
        let bytes: Data
    }

    struct Hit: Sendable {
        let width: Int
        let height: Int
        let reference: Data
        let delta: Data?
        let originY: Int?

        func decode() -> CGImage? {
            let pixels: Data
            if let delta, !delta.isEmpty {
                guard let raw = try? (delta as NSData).decompressed(using: .lz4),
                      raw.length == reference.count else { return nil }
                pixels = MotionReplayCache.difference(raw as Data, reference)
            } else {
                pixels = reference
            }
            return MotionReplayCache.bitmap(pixels, width: width, height: height)
        }
    }

    private struct Group {
        let reference: Reference
        var deltas: [Int: Data] = [:]
        // Two frames can share pixels even when the band has moved.
        var bandOrigins: [Int: Int] = [:]
        var bytes: Int
        var visit: UInt64
    }

    private struct State {
        var groups: [Key: Group] = [:]
        var retained = 0
        var streamOwner: ObjectIdentifier?
        var streamBytes = 0
        var writing = 0
        var visit: UInt64 = 0
        var generation: UInt64 = 0

        mutating func evictOldest(except key: Key? = nil) -> Bool {
            guard let oldest = groups.lazy.filter({ $0.key != key })
                .min(by: { $0.value.visit < $1.value.visit }) else { return false }
            retained -= oldest.value.bytes
            groups[oldest.key] = nil
            return true
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let writer = DispatchQueue(label: "cn.laogou.dogsc.motion-replay", qos: .utility, autoreleaseFrequency: .workItem)
    private static let format = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
    private let limit: Int
    var maximumFrameBytes: Int { min(limit, 40 * 1_024 * 1_024) }
    var retainedBytes: Int { lock.withLock { $0.retained } }
    var reservedBytes: Int { lock.withLock { $0.streamBytes } }
    var pendingWrites: Int { lock.withLock { $0.writing } }

    init(limit: Int = min(384 * 1_024 * 1_024, Int(ProcessInfo.processInfo.physicalMemory / 64))) {
        self.limit = max(0, limit)
    }

    // A single expensive layer can borrow part of the replay allowance for
    // ready-to-present pixels. Keep the rest for lossless seeks and edits.
    // Count the reservation against the same limit even for pending writes.
    func reserveStream(_ owner: ObjectIdentifier, frames: Int, frameBytes: Int) -> Int {
        let allowance = min(limit - min(limit / 4, 64 * 1_024 * 1_024),
                            Int(ProcessInfo.processInfo.physicalMemory / 96))
        return lock.withLock { state in
            guard state.streamOwner == nil || state.streamOwner == owner else { return 0 }
            let count = frameBytes > 0 ? max(0, min(frames, allowance / frameBytes)) : 0
            let reserved = count * frameBytes
            state.streamOwner = reserved > 0 ? owner : nil
            state.streamBytes = reserved
            while state.retained > limit - reserved {
                if !state.evictOldest() { break }
            }
            return count
        }
    }

    func releaseStream(_ owner: ObjectIdentifier) {
        lock.withLock { state in
            guard state.streamOwner == owner else { return }
            state.streamBytes = 0
            state.streamOwner = nil
        }
    }

    func clear() {
        lock.withLock {
            $0.generation &+= 1
            $0.groups.removeAll()
            $0.retained = 0
            $0.streamOwner = nil
            $0.streamBytes = 0
        }
    }

    func lookup(_ content: Content, frame: Int) -> Hit? {
        let key = Key(content, frame)
        return lock.withLock { state in
            guard let group = state.groups[key] else { return nil }
            let ref = group.reference
            let delta = group.deltas[frame]
            guard frame == ref.index || delta != nil else { return nil }
            state.visit &+= 1
            state.groups[key]?.visit = state.visit
            return Hit(width: ref.width, height: ref.height, reference: ref.bytes, delta: delta,
                       originY: group.bandOrigins[frame])
        }
    }

    /// A saturated encoder skips work. The playback thread never waits for
    /// compression and a slow cache cannot retain an unbounded image queue.
    func offer(_ bitmap: CGImage, content: Content, frame: Int, originY: Int? = nil) {
        guard Self.isBGRA(bitmap), bitmap.colorSpace?.name == CGColorSpace.sRGB,
              bitmap.bytesPerRow * bitmap.height <= maximumFrameBytes else { return }
        let key = Key(content, frame)
        let generation = lock.withLock { state -> UInt64? in
            guard state.writing < 2 else { return nil }
            state.writing += 1
            return state.generation
        }
        guard let generation else { return }
        writer.async { [weak self] in
            guard let self else { return }
            defer { lock.withLock { $0.writing -= 1 } }
            let ref = lock.withLock { $0.groups[key]?.reference }
            guard ref?.index != frame, let raw = bitmap.dataProvider?.data,
                  CFDataGetLength(raw) == bitmap.bytesPerRow * bitmap.height else { return }
            let bytes = raw as Data
            let encoded: Data
            if let ref {
                guard ref.width == bitmap.width, ref.height == bitmap.height,
                      ref.bytes.count == bytes.count else { return }
                // Many subtitle ticks have identical pixels. An empty delta
                // references the base directly, without copying or inflating it.
                if bytes == ref.bytes {
                    encoded = Data()
                } else {
                    let delta = Self.difference(bytes, ref.bytes)
                    guard let packed = try? (delta as NSData).compressed(using: .lz4),
                          packed.length < bytes.count / 2 else { return }
                    encoded = packed as Data
                }
            } else {
                encoded = bytes
            }
            lock.withLock { state in
                guard generation == state.generation, state.groups[key]?.deltas[frame] == nil else { return }
                let cost = encoded.count
                let available = limit - state.streamBytes
                guard cost + (state.groups[key]?.bytes ?? 0) <= available else { return }
                while cost + state.retained > available || (ref == nil && state.groups.count >= 48) {
                    guard state.evictOldest(except: key) else { return }
                }
                state.visit &+= 1
                if ref != nil {
                    guard state.groups[key] != nil else { return }
                    state.groups[key]?.deltas[frame] = encoded
                    state.groups[key]?.bytes += cost
                    state.groups[key]?.visit = state.visit
                } else {
                    let base = Reference(width: bitmap.width, height: bitmap.height, index: frame, bytes: bytes)
                    state.groups[key] = Group(reference: base, bytes: cost, visit: state.visit)
                }
                if let originY { state.groups[key]?.bandOrigins[frame] = originY }
                state.retained += cost
            }
        }
    }

    static func isBGRA(_ bitmap: CGImage) -> Bool {
        bitmap.bitsPerPixel == 32 && bitmap.bitsPerComponent == 8 && bitmap.bitmapInfo == format
            && bitmap.bytesPerRow >= bitmap.width * 4 && bitmap.decode == nil && !bitmap.isMask
    }

    static func bitmap(_ pixels: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, pixels.count % height == 0, pixels.count / height >= width * 4,
              let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: pixels.count / height, space: space, bitmapInfo: format,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    static func isOpaque(_ bitmap: CGImage) -> Bool {
        guard isBGRA(bitmap), let data = bitmap.dataProvider?.data,
              CFDataGetLength(data) == bitmap.bytesPerRow * bitmap.height,
              let start = CFDataGetBytePtr(data) else { return false }
        return withExtendedLifetime(data) {
            opaqueRows(start, width: bitmap.width, height: bitmap.height, stride: bitmap.bytesPerRow)
        }
    }

    static func opaqueRows(_ start: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> Bool {
        let row = 4 * width
        if stride == row { return DogSCMotionOpaque(start, stride * height) }
        // WebKit aligns wide snapshots to a GPU stride. Padding belongs to
        // storage only; never read it as visible alpha.
        for y in 0..<height {
            if !DogSCMotionOpaque(start.advanced(by: y * stride), row) { return false }
        }
        return true
    }

    // XOR is its own inverse. A stable background (even textured paper)
    // becomes runs of zeroes that can be compressed and restored losslessly.
    private static func difference(_ input: Data, _ reference: Data) -> Data {
        precondition(input.count == reference.count)
        var output = Data(count: input.count)
        output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                reference.withUnsafeBytes { (ref: UnsafeRawBufferPointer) in
                    DogSCMotionDelta(dst.bindMemory(to: UInt8.self).baseAddress,
                                     src.bindMemory(to: UInt8.self).baseAddress,
                                     ref.bindMemory(to: UInt8.self).baseAddress, src.count)
                }
            }
        }
        return output
    }
}
