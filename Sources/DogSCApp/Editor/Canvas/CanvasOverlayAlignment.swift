import RecorderCore
import SwiftUI

/// All bounds are normalized to the canvas, including the bounding box of
/// rotated stickers. A gesture captures these once, before editing the model.
struct CanvasOverlayAlignment {
    var peers: [CGRect] = []
    var size: CGSize = .zero
    var offset = NormalizedPoint(x: 0, y: 0)

    struct Gaps: Equatable {
        let before: ClosedRange<Double>
        let after: ClosedRange<Double>
    }
    struct Axis {
        let position: Double
        var guide: Double?
        var gaps: Gaps?
    }

    static func axis(_ value: Double, extent: Double, cross: Double, crossExtent: Double,
                     peers: [CGRect], vertical: Bool, length: CGFloat, enabled: Bool) -> Axis {
        let half = extent / 2
        let lower = max(0, min(half, 1 - half))
        let upper = 1 - lower
        var result = Axis(position: min(max(value, lower), upper))
        guard enabled else { return result }
        var distance = CanvasSnapMath.normalizedThreshold(along: length)
        func consider(_ target: Double, _ guide: Double?, gaps: Gaps? = nil) {
            let delta = abs(target - value)
            guard target >= lower - 1e-8, target <= upper + 1e-8, delta <= distance else { return }
            result = Axis(position: target, guide: guide, gaps: gaps)
            // A subpixel rounding tie must keep the centre ahead of an edge.
            distance = delta - 1e-8
        }
        consider(0.5, 0.5)
        consider(half, 0)
        consider(1 - half, 1)
        // Peer alignment has a smaller capture radius than the artboard.
        distance = min(distance, 5 / max(length, 1))
        var before: Double?, after: Double?
        for rect in peers {
            let lo = vertical ? rect.minY : rect.minX
            let hi = vertical ? rect.maxY : rect.maxX
            let mid = (lo + hi) * 0.5
            consider(mid, mid)
            consider(lo + half, lo)
            consider(hi - half, hi)
            let crossMin = vertical ? rect.minX : rect.minY
            let crossMax = vertical ? rect.maxX : rect.maxY
            guard crossMax > cross - crossExtent / 2, crossMin < cross + crossExtent / 2 else { continue }
            if hi <= value { before = max(before ?? hi, hi) }
            if lo >= value { after = min(after ?? lo, lo) }
        }
        if let before, let after, after - before > extent {
            let mid = (before + after) / 2
            let gaps = Gaps(before: before...(mid - half), after: (mid + half)...after)
            // Show equal spacing even when it coincides with the centre guide.
            if abs(result.position - mid) < 1e-8 {
                result.gaps = gaps
            } else {
                consider(mid, nil, gaps: gaps)
            }
        }
        return result
    }

    func resolve(_ point: NormalizedPoint, canvas: CGSize, enabled: Bool) -> (NormalizedPoint, Axis, Axis) {
        let x = point.x + offset.x, y = point.y + offset.y
        let horizontal = Self.axis(x, extent: size.width, cross: y, crossExtent: size.height,
            peers: peers, vertical: false, length: canvas.width, enabled: enabled)
        let vertical = Self.axis(y, extent: size.height, cross: x, crossExtent: size.width,
            peers: peers, vertical: true, length: canvas.height, enabled: enabled)
        return (NormalizedPoint(x: horizontal.position - offset.x, y: vertical.position - offset.y), horizontal, vertical)
    }
}

extension CanvasPreview {
    func alignment(for selection: EditorSelection, scene: FrameScene, canvas: CGSize) -> CanvasOverlayAlignment {
        var result = CanvasOverlayAlignment()
        func include(_ key: EditorSelection, _ center: NormalizedPoint, _ size: CGSize, _ opacity: Double,
                     offset: NormalizedPoint = .init(x: 0, y: 0)) {
            if key == selection {
                result.size = size
                result.offset = offset
            } else if opacity > 0.01, size.width > 0, size.height > 0 {
                result.peers.append(CGRect(x: center.x + offset.x - size.width / 2,
                    y: center.y + offset.y - size.height / 2, width: size.width, height: size.height))
            }
        }
        let aspect = max(canvas.width, 1) / max(canvas.height, 1)
        for sticker in scene.stickers {
            let image = resolvedStickerImages[sticker.relativePath]?.size ?? CGSize(width: 1, height: 1)
            let width = sticker.width * sticker.scale, height = width * max(image.height, 1) / max(image.width, 1)
            let c = abs(cos(sticker.rotationRadians)), s = abs(sin(sticker.rotationRadians))
            include(.sticker(sticker.id), sticker.position,
                CGSize(width: c * width + s * height, height: (s * width + c * height) * aspect),
                sticker.opacity, offset: sticker.offset)
        }
        for video in scene.videos {
            include(.videoClip(video.id), video.position,
                CGSize(width: video.width, height: video.width * video.aspect * aspect), video.opacity)
        }
        for motion in scene.animations {
            include(.animation(motion.id), motion.position,
                CGSize(width: motion.width, height: motion.width), motion.opacity)
        }
        return result
    }
}

struct CanvasGapMarks: View {
    let x: CanvasOverlayAlignment.Axis
    let y: CanvasOverlayAlignment.Axis

    var body: some View {
        Canvas { context, size in
            var path = Path()
            func mark(_ gaps: CanvasOverlayAlignment.Gaps?, vertical: Bool) {
                guard let gaps else { return }
                func point(_ t: Double, _ d: Double = 0) -> CGPoint {
                    vertical ? CGPoint(x: x.position * size.width + d, y: t * size.height)
                             : CGPoint(x: t * size.width, y: y.position * size.height + d)
                }
                for range in [gaps.before, gaps.after] {
                    path.move(to: point(range.lowerBound))
                    path.addLine(to: point(range.upperBound))
                    for t in [range.lowerBound, range.upperBound] {
                        path.move(to: point(t, -3))
                        path.addLine(to: point(t, 3))
                    }
                }
            }
            mark(x.gaps, vertical: false)
            mark(y.gaps, vertical: true)
            context.stroke(path, with: .color(.black.opacity(0.48)), lineWidth: 3)
            context.stroke(path, with: .color(EditorTheme.mediaAccent), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}
