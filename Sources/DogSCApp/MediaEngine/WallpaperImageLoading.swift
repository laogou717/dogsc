import AppKit
import CryptoKit
import Foundation
import ImageIO

/// Shared decoding for user-selected and macOS-managed wallpaper files.
/// This deliberately contains no bundled-wallpaper catalogue or product data.
enum WallpaperThumbnailDecoder {
    static let defaultMaximumPixelSize = 320

    static func image(
        at url: URL,
        maximumPixelSize: Int = defaultMaximumPixelSize,
        aspectRatio: CGFloat? = nil
    ) -> NSImage? {
        guard maximumPixelSize > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard var thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        if let aspectRatio, aspectRatio > 0 {
            let width = CGFloat(thumbnail.width)
            let height = CGFloat(thumbnail.height)
            let cropWidth = min(width, height * aspectRatio)
            let cropHeight = min(height, width / aspectRatio)
            let rect = CGRect(
                x: (width - cropWidth) / 2,
                y: (height - cropHeight) / 2,
                width: cropWidth,
                height: cropHeight
            )
            thumbnail = thumbnail.cropping(to: rect) ?? thumbnail
        }
        let representation = NSBitmapImageRep(cgImage: thumbnail)
        let image = NSImage(
            size: NSSize(width: thumbnail.width, height: thumbnail.height)
        )
        image.addRepresentation(representation)
        return image
    }

    static func decodedByteCost(of image: NSImage) -> Int {
        guard let representation = image.representations.first else { return 0 }
        return max(representation.pixelsWide, 0)
            * max(representation.pixelsHigh, 0)
            * 4
    }
}

enum WallpaperThumbnailLoader {
    static let gridCellAspectRatio: CGFloat = 92.0 / 50.0

    static func image(
        at url: URL,
        maximumPixelSize: Int = WallpaperThumbnailDecoder.defaultMaximumPixelSize,
        aspectRatio: CGFloat? = WallpaperThumbnailLoader.gridCellAspectRatio
    ) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let decodeTask = Task<NSImage?, Never>.detached(priority: .utility) {
            autoreleasepool {
                guard !Task.isCancelled else { return nil }
                return WallpaperThumbnailDecoder.image(
                    at: url,
                    maximumPixelSize: maximumPixelSize,
                    aspectRatio: aspectRatio
                )
            }
        }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }
}

/// Importing a preset can give an unchanged 6K wallpaper a new package
/// path. Reuse the live pixels across those paths so a scene cut does not
/// invalidate the preview's CGImage and force a new full-size GPU upload.
/// Values are weak: closing the editor releases every full-resolution image.
private actor WallpaperPixels {
    static let shared = WallpaperPixels()
    private let live = NSMapTable<NSData, NSImage>.strongToWeakObjects()

    func image(bytes: Data, digest: Data) -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if let hit = live.object(forKey: digest as NSData) { return hit }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let result = WallpaperFullImageLoader.decode(source) else { return nil }
        live.setObject(result, forKey: digest as NSData)
        return result
    }
}

enum WallpaperFullImageLoader {
    fileprivate static func decode(_ source: CGImageSource) -> NSImage? {
        let type = CGImageSourceGetType(source) as String?
        let tiled = type == "public.heic" || type == "public.heif"
        let options = tiled ? [kCGImageSourceShouldCache: false] : [kCGImageSourceShouldCacheImmediately: true]
        guard let raw = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
              !Task.isCancelled else { return nil }
        let image = tiled ? materializedWallpaper(raw) : raw
        guard !Task.isCancelled else { return nil }
        let result = NSImage(size: NSSize(width: image.width, height: image.height))
        result.addRepresentation(NSBitmapImageRep(cgImage: image))
        return result
    }

    // ImageIO can hand Core Image a tiled HEIC provider even with immediate
    // caching requested. The first uncovered frame would then synchronously
    // decode a 6K wallpaper. Resolve those tiles once on the loader, keeping
    // the source profile and size. Never down-convert HDR or deep images.
    private static func materializedWallpaper(_ image: CGImage) -> CGImage {
        guard image.bitsPerComponent == 8, let space = image.colorSpace, space.model == .rgb,
              image.height > 0, image.width <= 64 * 1_024 * 1_024 / image.height,
              let context = CGContext(data: nil, width: image.width, height: image.height,
                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return image }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }

    static func image(at url: URL) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let decodeTask = Task<NSImage?, Never>.detached(priority: .userInitiated) {
            // Hash the compressed local file off the display and UI queues.
            // Avoid reading unbounded assets into memory just to deduplicate.
            if url.isFileURL, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size <= 64 * 1_024 * 1_024, !Task.isCancelled,
               let data = try? Data(contentsOf: url), !Task.isCancelled {
                let digest = Data(SHA256.hash(data: data))
                return await WallpaperPixels.shared.image(bytes: data, digest: digest)
            }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return decode(source)
        }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }
}
