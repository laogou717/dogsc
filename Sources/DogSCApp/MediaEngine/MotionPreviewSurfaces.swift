import CoreImage
import CoreVideo
import os

/// Convert WebKit bitmaps on the preparation worker. A lazy CGImage node
/// would otherwise acquire and populate a Core Image surface on the serial
/// display queue. The CIImage owns its buffer until the GPU is done with it.
final class MotionPreviewSurfaces: Sendable {
    private struct Storage {
        let width: Int
        let height: Int
        let pool: CVPixelBufferPool
    }
    private let storage = OSAllocatedUnfairLock(uncheckedState: Optional<Storage>.none)
    private let surfaceLimit: Int

    init(frameLimit: Int = 12) {
        // The active window plus a reference and frames in transit to Metal.
        surfaceLimit = frameLimit + 5
    }

    // Published only after unlocking the destination. The buffer is
    // immutable for its entire lifetime, including use by another worker.
    struct Upload: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let colorSpace: CGColorSpace
        let opaque: Bool

        var image: CIImage {
            CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
        }
    }

    /// Occasionally flatten a large patch into a fresh surface, so an old
    /// title or graphic that finished moving stops expanding later captures.
    /// Neither the reference nor any buffer still in use by Metal is mutated.
    func upload(_ bitmap: CGImage, checkOpacity: Bool = true,
                over reference: CVPixelBuffer? = nil, x: Int = 0, y: Int = 0) -> Upload? {
        let bytes = bitmap.bytesPerRow * bitmap.height
        guard MotionReplayCache.isBGRA(bitmap),
              let space = bitmap.colorSpace, space.name == CGColorSpace.sRGB,
              bytes <= 64 * 1_024 * 1_024 else { return nil }
        let width = reference.map(CVPixelBufferGetWidth) ?? bitmap.width
        let height = reference.map(CVPixelBufferGetHeight) ?? bitmap.height
        guard x >= 0, y >= 0, x <= width - bitmap.width, y <= height - bitmap.height,
              width * height <= 16 * 1_024 * 1_024 else { return nil }
        // CoreVideo lazily installs its IOSurface notifier on first checkout.
        // Two WebKit workers can reach the same new pool at once. Serialize
        // checkout with pool creation, then copy the pixels outside the lock.
        let buffer = storage.withLockUnchecked { slot -> CVPixelBuffer? in
            if slot?.width != width || slot?.height != height {
                let attributes: [String: Any] = [
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ]
                var pool: CVPixelBufferPool?
                guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
                      let pool else { return nil }
                slot = Storage(width: width, height: height, pool: pool)
            }
            // Native 5K text snapshots otherwise force a synchronous upload
            // on the display queue. Limit large surfaces to the current and
            // next frame plus two in flight. Pool exhaustion uses CGImage.
            let limit = width * height * 4 > 40 * 1_024 * 1_024 ? 4 : surfaceLimit
            let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: limit] as CFDictionary
            var result: CVPixelBuffer?
            guard let pool = slot?.pool,
                  CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &result) == kCVReturnSuccess
            else { return nil }
            return result
        }
        guard let buffer, let data = bitmap.dataProvider?.data,
              CFDataGetLength(data) == bytes,
              let src = CFDataGetBytePtr(data),
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { withExtendedLifetime(data) {} }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            guard let dst = CVPixelBufferGetBaseAddress(buffer), stride >= width * 4 else { return nil }
            if let reference {
                guard CVPixelBufferGetPixelFormatType(reference) == kCVPixelFormatType_32BGRA,
                      CVPixelBufferLockBaseAddress(reference, .readOnly) == kCVReturnSuccess else { return nil }
                defer { CVPixelBufferUnlockBaseAddress(reference, .readOnly) }
                let pitch = CVPixelBufferGetBytesPerRow(reference)
                guard let base = CVPixelBufferGetBaseAddress(reference), pitch >= width * 4 else { return nil }
                for row in 0..<height {
                    memcpy(dst.advanced(by: row * stride), base.advanced(by: row * pitch), width * 4)
                }
            }
            let target = dst.advanced(by: (height - y - bitmap.height) * stride + x * 4)
            if stride == bitmap.bytesPerRow && bitmap.width == width {
                memcpy(target, src, bytes)
            } else {
                for row in 0..<bitmap.height {
                    memcpy(target.advanced(by: row * stride), src.advanced(by: row * bitmap.bytesPerRow), bitmap.width * 4)
                }
            }
        }
        // CGDataProvider.data may copy the entire bitmap. Reuse the
        // bytes already borrowed for upload rather than reading it twice.
        let opaque = checkOpacity && MotionReplayCache.opaqueRows(src, width: bitmap.width, height: bitmap.height,
                                                                  stride: bitmap.bytesPerRow)
        return Upload(buffer: buffer, colorSpace: space, opaque: opaque)
    }
}
