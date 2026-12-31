import AVFoundation
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Quick source comparisons for dialogue editing. Decodes small primary
/// frames off the UI thread. The full canvas snapshot remains authoritative
/// for effects, geometry, subtitles and exact frame inspection.
enum AgentCanvasReview {
    struct Item: Sendable {
        let outputTime: Double
        let sample: SpeechScreenReview.Sample?
    }
    struct Sheet: Sendable {
        let jpeg: Data
        let columns: Int
        let actualTimes: [Double?]
    }

    static func times(_ raw: Any?, duration: Double) throws -> [Double] {
        guard let numbers = raw as? [NSNumber], (2...9).contains(numbers.count),
              numbers.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite &&
                  $0.doubleValue >= 0 && $0.doubleValue < duration }) else {
            throw AgentCanvasSnapshot.SnapshotError("Provide 2...9 output times in seconds, each >= 0 and before the end.")
        }
        return numbers.map(\.doubleValue)
    }

    static func render(_ items: [Item], progress: (@MainActor @Sendable (Int, Double?) -> Void)? = nil) async throws -> Sheet {
        try Task.checkCancellation()
        guard (2...9).contains(items.count) else { throw AgentCanvasSnapshot.SnapshotError("Invalid sheet size.") }
        let columns = items.count <= 4 ? 2 : 3
        let rows = (items.count + columns - 1) / columns
        let w = 336, h = 212
        guard let context = CGContext(data: nil, width: w * columns, height: h * rows,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw AgentCanvasSnapshot.SnapshotError("Could not create the source review sheet.")
        }
        context.setFillColor(gray: 0.09, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w * columns, height: h * rows))
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 13, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
        ]
        var readers: [URL: AVAssetImageGenerator] = [:]
        var actualTimes: [Double?] = []
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let x = CGFloat((index % columns) * w)
            let y = CGFloat((rows - 1 - index / columns) * h)
            var actual: Double?
            if let sample = item.sample {
                let reader = readers[sample.url] ?? AVAssetImageGenerator(asset: AVURLAsset(url: sample.url))
                readers[sample.url] = reader
                reader.appliesPreferredTrackTransform = true
                reader.maximumSize = CGSize(width: w, height: h - 24)
                let tolerance = CMTime(seconds: sample.tolerance, preferredTimescale: 60_000)
                reader.requestedTimeToleranceBefore = tolerance
                reader.requestedTimeToleranceAfter = tolerance
                if let frame = try? await reader.image(at: CMTime(seconds: sample.time, preferredTimescale: 60_000)),
                   sample.accepts(frame.actualTime.seconds) {
                    actual = frame.actualTime.seconds
                    let scale = min(CGFloat(w - 4) / CGFloat(frame.image.width), CGFloat(h - 26) / CGFloat(frame.image.height))
                    let width = CGFloat(frame.image.width) * scale, height = CGFloat(frame.image.height) * scale
                    context.draw(frame.image, in: CGRect(x: x + (CGFloat(w) - width) / 2,
                        y: y + 23 + (CGFloat(h - 24) - height) / 2, width: width, height: height))
                }
            }
            actualTimes.append(actual)
            await progress?(index + 1, actual == nil ? nil : item.outputTime)
            let label = String(format: "%d   %.3f s", index + 1, item.outputTime) + (actual == nil ? "   N/A" : "")
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
            context.textPosition = CGPoint(x: x + 7, y: y + 6)
            CTLineDraw(line, context)
        }
        try Task.checkCancellation()
        guard actualTimes.contains(where: { $0 != nil }) else {
            throw AgentCanvasSnapshot.SnapshotError("No usable source video at these times. Check the composited canvas with canvas_snapshot.")
        }
        let data = NSMutableData()
        guard let sheet = context.makeImage(),
              let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw AgentCanvasSnapshot.SnapshotError("Could not encode the source review sheet.") }
        CGImageDestinationAddImage(writer, sheet, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw AgentCanvasSnapshot.SnapshotError("Failed to finalize the source review sheet.") }
        return Sheet(jpeg: data as Data, columns: columns, actualTimes: actualTimes)
    }
}
