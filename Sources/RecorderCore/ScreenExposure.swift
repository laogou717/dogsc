import Foundation

public struct ScreenExposure: Sendable, Equatable {
    public let center, horizontal, vertical, xx, yy, xy: SIMD2<Double>

    init?(previous: ScreenSceneEvaluation, current: ScreenSceneEvaluation, next: ScreenSceneEvaluation,
          width: Double, height: Double, strength: Double) {
        guard previous.finalRect != next.finalRect || previous.rotationX != next.rotationX ||
            previous.rotationY != next.rotationY || previous.rotationZ != next.rotationZ ||
            previous.projectionAnchor != next.projectionAnchor || previous.perspective != next.perspective ||
            previous.optics.tiltTransition != next.optics.tiltTransition
        else { return nil }
        let unit = CompositionRect(x: 0, y: 0, width: 1, height: 1)
        func mapping(_ frame: ScreenSceneEvaluation) -> ProjectedScreenPointMapper? {
            frame.projectedQuad(in: frame.finalRect).projector(from: unit)
        }
        guard let start = mapping(previous), let middle = mapping(current), let end = mapping(next) else { return nil }
        func flow(_ u: Double, _ v: Double) -> SIMD2<Double> {
            let p = CompositionPoint(x: (1 + u) * width / 2, y: (1 + v) * height / 2)
            guard let uv = middle.unproject(p), let a = start.project(uv), let b = end.project(uv) else { return .zero }
            return SIMD2(b.x - a.x, b.y - a.y) * (strength * 0.5)
        }
        let c = flow(0, 0), r = flow(1, 0), l = flow(-1, 0), b = flow(0, 1), t = flow(0, -1)
        center = c
        horizontal = (r - l) / 2
        vertical = (b - t) / 2
        xx = (r + l) / 2 - c
        yy = (b + t) / 2 - c
        xy = flow(1, 1) - r - b + c
        guard [center, horizontal, vertical, xx, yy, xy].contains(where: { hypot($0.x, $0.y) > 0.1 }) else { return nil }
    }
}
