import Foundation

public extension ZoomBezierCurve {
    static let pointerReach = ZoomBezierCurve(x1: 0.595, y1: 0, x2: 0.003, y2: 1)
    static let pointerPoint = ZoomBezierCurve(x1: 0.61, y1: 0, x2: 0.124, y2: 1)
    static let pointerFlick = ZoomBezierCurve(x1: 0.879, y1: 0, x2: 0.06, y2: 1)
}

struct PointerGlide: Sendable {
    struct Pose {
        let point: NormalizedPoint
        let rotation: Double
    }

    private struct Stroke: Sendable {
        let start: Int
        let end: Int
        let bend: Double
    }
    private var strokes: [Stroke] = []

    init(events: [PointerEventRecord]) {
        guard events.count > 1 else { return }
        var start = 0
        for i in 1..<events.count {
            let a = events[i - 1], b = events[i]
            let dt = b.time - a.time
            let hold = a.location == b.location && dt >= 0.045
            let drag = a.isDragging == true || b.isDragging == true || a.cursorAssetID == .systemClosedHand
            let skip = dt <= 0 || dt > 0.12 || hold || drag
            guard skip || b.kind != .move || a.cursorAssetID != b.cursorAssetID || i == events.count - 1 else { continue }
            let end = skip ? i - 1 : i
            if let stroke = Self.fit(events, start, end) { strokes.append(stroke) }
            start = i
        }
    }

    private static func fit(_ events: [PointerEventRecord], _ start: Int, _ end: Int) -> Stroke? {
        guard end - start >= 2 else { return nil }
        let a = events[start], b = events[end]
        guard a.kind == .move, (0.10...1.6).contains(b.time - a.time) else { return nil }
        let dx = b.location.x - a.location.x, dy = b.location.y - a.location.y
        let length2 = dx * dx + dy * dy
        let stops = end == events.count - 1 || events[end + 1].time - b.time > 0.12
        let aims = b.kind != .move || (end + 1 < events.count && events[end + 1].kind != .move
            && events[end + 1].time - b.time < 0.18
            && hypot(events[end + 1].location.x - b.location.x, events[end + 1].location.y - b.location.y) < 0.012)
        guard length2 >= 0.14 * 0.14, aims || stops, b.time - a.time >= 0.18 else { return nil }

        var furthest = 0.0, numerator = 0.0, denominator = 0.0
        for i in (start + 1)..<end {
            let x = events[i].location.x - a.location.x, y = events[i].location.y - a.location.y
            let along = (x * dx + y * dy) / length2
            let across = (y * dx - x * dy) / length2
            guard along >= furthest - 0.055, along <= 1.055, abs(across) <= 0.18 else { return nil }
            furthest = max(furthest, along)
            let weight = 4 * along * (1 - along)
            numerator += across * weight
            denominator += weight * weight
        }
        let bend = min(0.10, max(-0.10, numerator / max(denominator, 0.001)))
        return Stroke(start: start, end: end, bend: bend)
    }

    func pose(at time: Double, index: Int, events: [PointerEventRecord]) -> Pose? {
        var lo = 0, hi = strokes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if strokes[mid].end <= index { lo = mid + 1 } else { hi = mid }
        }
        guard lo < strokes.count, strokes[lo].start <= index else { return nil }
        let stroke = strokes[lo], a = events[stroke.start], b = events[stroke.end]
        let dx = b.location.x - a.location.x, dy = b.location.y - a.location.y
        let distance = hypot(dx, dy)
        let curve: ZoomBezierCurve = distance > 0.2 ? .pointerReach : .pointerPoint
        let k = curve.value(at: (time - a.time) / (b.time - a.time))
        let lean = 4 * k * (1 - k)
        let bend = lean * stroke.bend
        let point = NormalizedPoint(x: a.location.x + dx * k - dy * bend,
                                    y: a.location.y + dy * k + dx * bend).constrained(to: 0)
        var heading = atan2(dx, -dy) + 34 * Double.pi / 180
        if heading > .pi { heading -= 2 * .pi }
        let angle = -tanh(heading) * 0.235 * lean * min(1, distance / 0.26)
        return Pose(point: point, rotation: angle)
    }
}
