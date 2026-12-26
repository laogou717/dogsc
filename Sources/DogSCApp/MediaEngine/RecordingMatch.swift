import AVFoundation
import os
import RecorderCore

/// Locate an outgoing screen inside the next recording (e.g. the same screen
/// in a smaller monitor). The result is in source coordinates, independent of
/// playback resolution. Never run image analysis on the display or writer loop.
enum RecordingMatch {
    private struct Frame: Hashable {
        let file: EditorMediaFileVersion
        let time: CMTimeValue

        func thumbnail() async throws -> CGImage {
            let asset = AVURLAsset(url: URL(fileURLWithPath: file.standardizedPath))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: Luma.w, height: Luma.w)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            return try await generator.image(at: CMTime(value: time, timescale: 60_000)).image
        }
    }

    /// Cache only the measurement, never pixels or decoders. Repeated scrubs,
    /// zoom changes and cuts elsewhere leave the two source timestamps intact.
    private struct Pair: Hashable { let before, after: Frame }
    private static let cache = OSAllocatedUnfairLock(initialState: [Pair: CGRect]())

    static func regions(for request: EditorMediaRequest, plan: ProjectTimelineMediaPlan) async throws -> [UUID: NormalizedCrop] {
        guard !request.matchCuts.isEmpty else { return [:] }
        func frame(_ slice: TimelineMediaSlice, _ local: Double) -> Frame? {
            let id = slice.sourceID
            let input = id == RecordingSource.primaryID ? request.source : request.additionalSources[id]?.screen
            guard let file = input?.version, let start = plan.sources[id]?.videoRange.start else { return nil }
            return Frame(file: file, time: CMTime(seconds: start + local, preferredTimescale: 60_000).value)
        }
        var result: [UUID: NormalizedCrop] = [:]
        for (a, b) in zip(plan.primary.slices, plan.primary.slices.dropFirst()) where request.matchCuts.contains(b.segmentID) {
            try Task.checkCancellation()
            guard a.media == nil, b.media == nil, a.sourceID != b.sourceID,
                  let before = frame(a, a.sourceStart + max(0, a.duration - 1.0 / 60) * a.sourceTimeScale),
                  let after = frame(b, b.sourceStart) else { continue }
            let key = Pair(before: before, after: after)
            let region: CGRect
            if let value = cache.withLock({ $0[key] }) {
                region = value
            } else {
                // A missing thumbnail must never make otherwise playable media fail to open.
                guard let outgoing = try? await before.thumbnail() else { continue }
                try Task.checkCancellation()
                guard let incoming = try? await after.thumbnail() else { continue }
                try Task.checkCancellation()
                region = locate(outgoing, in: incoming) ?? .zero
                try Task.checkCancellation()
                cache.withLock { entries in
                    if entries.count >= 128, let first = entries.keys.first { entries.removeValue(forKey: first) }
                    entries[key] = region
                }
            }
            if !region.isEmpty {
                result[b.segmentID] = NormalizedCrop(x: region.minX, y: region.minY, width: region.width, height: region.height)
            }
        }
        try Task.checkCancellation()
        return result
    }

    // Both images use the same normalized grid. An integral image gives the
    // average brightness of a tile at any scale in four array reads.
    private struct Luma {
        static let w = 2048, h = 1152, stride = w + 1
        let sums: [Int32]

        init?(_ image: CGImage) {
            let w = Self.w, h = Self.h
            guard let gray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                         space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let data = context.data else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let pixels = data.assumingMemoryBound(to: UInt8.self)
            var table = [Int32](repeating: 0, count: Self.stride * (h + 1))
            for y in 0..<h {
                var row: Int32 = 0
                for x in 0..<w {
                    row += Int32(pixels[y * w + x])
                    let i = y * Self.stride + x + 1
                    table[i + Self.stride] = table[i] + row
                }
            }
            sums = table
        }

        func tile(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Double {
            let a = y * Self.stride + x, b = a + h * Self.stride
            return Double(sums[b + w] - sums[b] - sums[a + w] + sums[a]) / Double(w * h)
        }
    }

    private struct Box {
        let x, y, w: Int
        var h: Int { (w * 9 + 8) / 16 }
        var valid: Bool {
            w >= Luma.w * 5 / 16 && w <= Luma.w && x >= 0 && y >= 0 &&
                x + w <= Luma.w && y + h <= Luma.h
        }
    }

    /// Contrast-normalized tile correlation. Reject featureless templates,
    /// competing copies, and layouts where an unmodified cut is just as good.
    private struct Template {
        let columns, rows: Int
        var samples: [Double] = []
        let energy: Double
        init(_ image: Luma, detail: Int) {
            columns = 16 * detail
            rows = 9 * detail
            let size = Luma.w / columns
            for y in 0..<rows {
                for x in 0..<columns { samples.append(image.tile(x * size, y * size, size, size)) }
            }
            let mean = samples.reduce(0, +) / Double(samples.count)
            samples = samples.map { $0 - mean }
            energy = samples.reduce(0) { $0 + $1 * $1 }
        }

        func score(_ image: Luma, _ box: Box) -> Double {
            var sum = 0.0, squared = 0.0, dot = 0.0
            for j in 0..<rows {
                let y = j * box.h / rows, h = (j + 1) * box.h / rows - y
                for i in 0..<columns {
                    let x = i * box.w / columns, w = (i + 1) * box.w / columns - x
                    let value = image.tile(box.x + x, box.y + y, w, h)
                    sum += value
                    squared += value * value
                    dot += value * samples[j * columns + i]
                }
            }
            return 2 * dot / max(1, energy + squared - sum * sum / Double(samples.count))
        }

        /// On a zoomed 5K screen a one-pixel error in the search grid is
        /// visible. Integrate fractional tile edges instead of rounding them.
        func refine(_ image: Luma, _ box: Box) -> CGRect? {
            let width = Double(Luma.w), height = Double(Luma.h)
            var top = [Double](repeating: 0, count: columns + 1)
            func similarity(_ cx: Double, _ cy: Double, _ w: Double) -> Double {
                let h = w * height / width
                let x = cx - w / 2, y = cy - h / 2
                guard x >= 0, y >= 0, x + w <= width, y + h <= height else { return -1 }
                let side = w / Double(columns)
                let area = side * side
                var sum = 0.0, squared = 0.0, dot = 0.0
                for j in 0...rows {
                    let v = y + Double(j) * side, iy = min(Int(v), Luma.h - 1)
                    let dy = v - Double(iy)
                    var left = 0.0
                    for i in 0...columns {
                        let u = x + Double(i) * side, ix = min(Int(u), Luma.w - 1)
                        let dx = u - Double(ix)
                        let a = iy * Luma.stride + ix, b = a + Luma.stride
                        let upper = Double(image.sums[a]) + Double(image.sums[a + 1] - image.sums[a]) * dx
                        let lower = Double(image.sums[b]) + Double(image.sums[b + 1] - image.sums[b]) * dx
                        let integral = upper + (lower - upper) * dy
                        let strip = integral - top[i]
                        top[i] = integral
                        if j > 0 && i > 0 {
                            let value = (strip - left) / area
                            sum += value
                            squared += value * value
                            dot += value * samples[(j - 1) * columns + i - 1]
                        }
                        left = strip
                    }
                }
                return 2 * dot / max(1, energy + squared - sum * sum / Double(samples.count))
            }

            var w = Double(box.w), cx = Double(box.x) + w / 2, cy = Double(box.y) + Double(box.h) / 2
            var score = similarity(cx, cy, w)
            // Search around the centre so changing the width doesn't also
            // shift the subject. Move each opposing edge by the same step.
            for step in [4.0, 2, 1, 0.5, 0.25, 0.125, 0.0625] {
                if Task.isCancelled { return nil }
                for (dx, dy, dw) in [(step, 0.0, 0.0), (0.0, step, 0.0), (0.0, 0.0, step * 2)] {
                    for sign in [-1.0, 1.0] {
                        let s = similarity(cx + sign * dx, cy + sign * dy, w + sign * dw)
                        if s > score {
                            cx += sign * dx
                            cy += sign * dy
                            w += sign * dw
                            score = s
                            break
                        }
                    }
                }
            }
            let scale = w / width
            // A false match would create a new zoom. Prefer the authored
            // transition if only the large blocks of colour line up.
            guard score >= 0.88, scale < 0.98 else { return nil }
            return CGRect(x: cx / width - scale / 2, y: cy / height - scale / 2, width: scale, height: scale)
        }
    }

    static func locate(_ outgoing: CGImage, in incoming: CGImage) -> CGRect? {
        let ratio = Double(outgoing.width * incoming.height) / Double(incoming.width * outgoing.height)
        guard abs(ratio - 1) < 0.005, !Task.isCancelled, let source = Luma(outgoing) else { return nil }
        let coarse = Template(source, detail: 1)
        guard coarse.energy > Double(coarse.samples.count) * 15 * 15,
              !Task.isCancelled, let target = Luma(incoming) else { return nil }
        let identity = coarse.score(target, Box(x: 0, y: 0, w: Luma.w))
        guard identity < 0.90 else { return nil }
        var candidates: [(Box, Double)] = []
        // At each scale compare a 16 × 9 grid. Require an unambiguous
        // improvement over simply carrying the preceding viewport across.
        for w in stride(from: Luma.w * 5 / 16, through: Luma.w * 15 / 16, by: 32) {
            if Task.isCancelled { return nil }
            for y in stride(from: 0, through: Luma.h - w * 9 / 16, by: 18) {
                for x in stride(from: 0, through: Luma.w - w, by: 32) {
                    let box = Box(x: x, y: y, w: w)
                    let score = coarse.score(target, box)
                    if score > 0.65 { candidates.append((box, score)) }
                }
            }
        }
        guard var (best, score) = candidates.max(by: { $0.1 < $1.1 }), score > max(0.76, identity + 0.08),
              !candidates.contains(where: { box, s in
                  s > score - 0.04 && (abs(box.x - best.x) + abs(box.y - best.y) + abs(box.w - best.w)) > best.w / 3
              }) else { return nil }
        for step in [16, 8, 4] {
            if Task.isCancelled { return nil }
            let template = Template(source, detail: 32 / step)
            let center = best
            score = -1
            for dx in -2...2 {
                for dy in -2...2 {
                    for dw in -2...2 {
                        let box = Box(x: center.x + dx * step, y: center.y + dy * step, w: center.w + dw * step)
                        guard box.valid else { continue }
                        let s = template.score(target, box)
                        if s > score { best = box; score = s }
                    }
                }
            }
        }
        return Template(source, detail: 16).refine(target, best)
    }
}
