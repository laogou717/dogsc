import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MediaFileRevision {
    static func key(_ url: URL) -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return "\(url.path)|missing" }
        return "\(url.path)|\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }
}

final class ImageMediaFrameCache: @unchecked Sendable {
    static let shared = ImageMediaFrameCache()

    struct Information: Sendable {
        let aspectRatio: Double
        let animationDuration: TimeInterval?
    }

    private final class Sequence: NSObject {
        let fingerprint: String
        var checkedAt: TimeInterval = .greatestFiniteMagnitude
        let source: CGImageSource
        let information: Information
        let ends: [TimeInterval]
        let orientation: Int32

        init?(url: URL, fingerprint: String) {
            self.fingerprint = fingerprint
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                  width.doubleValue > 0, height.doubleValue > 0 else { return nil }
            self.source = source
            orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
            let aspect = width.doubleValue / height.doubleValue
            var ends: [TimeInterval] = []
            var duration: TimeInterval = 0
            if CGImageSourceGetType(source) as String? == UTType.gif.identifier,
               CGImageSourceGetCount(source) > 1 {
                for index in 0..<CGImageSourceGetCount(source) {
                    let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                    let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                    let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
                        ?? (gif?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue ?? 0.1
                    duration += delay.isFinite && delay > 0 ? max(delay, 0.01) : 0.1
                    ends.append(duration)
                }
            }
            self.ends = ends
            information = Information(aspectRatio: (5...8).contains(orientation) ? 1 / aspect : aspect,
                animationDuration: ends.isEmpty ? nil : duration)
        }

        func frameIndex(at time: TimeInterval) -> Int {
            guard let duration = information.animationDuration else { return 0 }
            let phase = (time.isFinite ? max(time, 0) : 0).truncatingRemainder(dividingBy: duration)
            var lower = 0, upper = ends.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if phase < ends[middle] { upper = middle } else { lower = middle + 1 }
            }
            return min(lower, ends.count - 1)
        }
    }

    private final class Slot {
        let lock = NSLock()
        var sequence: Sequence?
    }
    private let directoryLock = NSLock()
    private func slot(for url: URL) -> Slot {
        directoryLock.withLock {
            if let existing = sequences.object(forKey: url as NSURL) { return existing }
            let slot = Slot()
            sequences.setObject(slot, forKey: url as NSURL)
            return slot
        }
    }
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let sequences: NSCache<NSURL, Slot> = {
        let cache = NSCache<NSURL, Slot>()
        cache.countLimit = 16
        return cache
    }()
    private let frames: NSCache<NSString, CIImage> = {
        let cache = NSCache<NSString, CIImage>()
        cache.totalCostLimit = 128 * 1_024 * 1_024
        return cache
    }()

    private func sequence(for url: URL, in slot: Slot, revision: String? = nil) -> Sequence? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = slot.sequence, now - cached.checkedAt <= 0.5,
           revision == nil || revision == cached.fingerprint { return cached }
        let fingerprint = MediaFileRevision.key(url)
        if let cached = slot.sequence, fingerprint == cached.fingerprint {
            cached.checkedAt = now
            return cached
        }
        slot.sequence = nil
        guard let sequence = Sequence(url: url, fingerprint: fingerprint) else { return nil }
        sequence.checkedAt = now
        slot.sequence = sequence
        return sequence
    }

    func invalidate(at url: URL) {
        directoryLock.withLock { sequences.removeObject(forKey: url as NSURL) }
    }

    func information(at url: URL) -> Information? {
        let slot = slot(for: url)
        slot.lock.lock()
        defer { slot.lock.unlock() }
        return sequence(for: url, in: slot)?.information
    }

    func frame(at url: URL, time: TimeInterval, revision: String? = nil) -> CIImage? {
        sample(at: url, time: time, revision: revision)?.image
    }

    func sample(at url: URL, time: TimeInterval, revision: String? = nil) -> (image: CIImage, key: String)? {
        let slot = slot(for: url)
        slot.lock.lock()
        defer { slot.lock.unlock() }
        guard let sequence = sequence(for: url, in: slot, revision: revision) else { return nil }
        let index = sequence.frameIndex(at: time)
        let key = "\(sequence.fingerprint):\(index)" as NSString
        if let image = frames.object(forKey: key) { return (image, key as String) }
        guard let cg = CGImageSourceCreateImageAtIndex(sequence.source, index,
            [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let image = CIImage(cgImage: cg).oriented(forExifOrientation: sequence.orientation)
        frames.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return (image, key as String)
    }

    func cgImage(at url: URL, time: TimeInterval) -> CGImage? {
        guard let image = frame(at: url, time: time) else { return nil }
        return context.createCGImage(image, from: image.extent)
    }
}
