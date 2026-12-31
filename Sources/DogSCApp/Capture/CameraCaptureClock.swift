import Foundation

struct CameraCaptureClock {
    static func isFixedInterval(_ interval: Double) -> Bool {
        let frames = (interval * 30).rounded()
        return (1...2).contains(frames) && abs(interval - frames / 30) <= 2.0 / 90_000
    }

    private struct Observation {
        var time: Double
        var latency: Double
    }

    private var previous: Observation?
    private var windowStart = 0.0
    private var floor: Observation?
    private var history: [Observation] = []
    private var origin: Observation?
    private var verified: Observation?
    private var rate = 0.0
    private var correction = 0.0
    private var carried = 0.0

    mutating func hostTime(sample: Double, received: Double) -> Double {
        guard sample.isFinite, received.isFinite else { return sample }
        let now = Observation(time: sample, latency: received - sample)
        guard let last = previous else {
            previous = now
            return sample
        }
        let delta = sample - last.time
        guard delta > 0 else { return sample + correction }
        previous = now

        guard Self.isFixedInterval(delta) else {
            if correction > 0, abs(last.latency - now.latency - correction) < 0.010,
               delta > correction + 0.015 {
                correction = 0
            }
            carried = correction
            origin = nil
            verified = nil
            floor = nil
            rate = 0
            history.removeAll(keepingCapacity: true)
            return sample + correction
        }
        if floor == nil { windowStart = sample }
        if now.latency < (floor?.latency ?? .infinity) { floor = now }
        if sample - windowStart >= 8, let minimum = floor {
            history.append(minimum)
            floor = nil
            if history.count == 4 {
                let stable = zip(history, history.dropFirst()).allSatisfy { prior, point in
                    let slope = (point.latency - prior.latency) / (point.time - prior.time)
                    return (0.0005...0.0015).contains(slope)
                }
                let first = history.removeFirst()
                let slope = (minimum.latency - first.latency) / (minimum.time - first.time)
                let base = origin ?? first
                let overall = (minimum.latency - base.latency) / (minimum.time - base.time)
                if stable, (0.0008...0.0013).contains(slope), (0.0008...0.0013).contains(overall) {
                    origin = base
                    verified = minimum
                    rate = slope
                }
            }
        }
        if let origin, let verified {
            let measured = verified.latency - origin.latency + min(sample - verified.time, 16) * rate
            let target = carried + measured
            correction += min(max(target - correction, -0.004 * delta), 0.004 * delta)
            correction = max(0, correction)
        }
        return sample + correction
    }
}
