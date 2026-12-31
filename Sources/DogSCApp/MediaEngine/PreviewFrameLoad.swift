import Foundation
import os

final class PreviewFrameLoad: Sendable {
    struct Sample: Sendable {
        private var targetRate = 60.0
        private var previous: Double?
        private var completed: Double?
        private var smoothSince: Double?
        private var cooldown = 0.0
        private var lastBorrowed: Double?
        private var windowStart = 0.0
        private var displayed = 0
        private var renderCost = 0.0
        private var capacity = 0
        private var lastHitch: Double?
        private var lastRestart: Double?
        private(set) var yielded = false
        private(set) var sharedFrames = 0

        mutating func setDisplayRate(_ hertz: Int) {
            let target = Double((48...59).contains(hertz) ? hertz : 60)
            guard target != targetRate else { return }
            targetRate = target
            resetWindow()
        }

        mutating func resetWindow() {
            previous = nil
            completed = nil
            smoothSince = nil
            capacity = 0
            lastBorrowed = nil
        }

        mutating func presented(at time: Double, shared: Bool = false) {
            guard time > 0, time.isFinite else { return }
            if let previous {
                guard time > previous else { return }
                if time - previous > 0.045 { pressure(at: time) }
            }
            previous = time
            if shared { sharedFrames += 1 }
            guard time >= cooldown else { return }
            if smoothSince == nil {
                smoothSince = time
                windowStart = time
                displayed = 0
                return
            }
            displayed += 1
            let elapsed = time - windowStart
            guard elapsed >= (yielded ? 2 : 0.5) else { return }
            let rate = Double(displayed) / elapsed * (60 / targetRate)
            displayed = 0
            windowStart = time
            if rate < 51 || renderCost > 0.011 {
                pressure(at: time)
                return
            }
            if yielded {
                guard rate >= 55, renderCost < 0.007, let completed,
                      abs(time - completed) < 0.040 else {
                    smoothSince = nil
                    return
                }
                let quietPeriod = lastRestart == nil ? 10.0 : 30.0
                guard let smoothSince, time - smoothSince >= quietPeriod else { return }
                yielded = false
                lastRestart = time
            }
            let restartAge = lastRestart.map { time - $0 } ?? .infinity
            let hitchAge = time - (lastHitch ?? -.infinity)
            if restartAge < 2.5 || rate < 54 || renderCost >= 0.008 { capacity = 16 }
            else if restartAge < 5 || hitchAge < 3 { capacity = 36 }
            else if restartAge >= 10, hitchAge >= 8, time - (smoothSince ?? time) >= 3,
                    rate >= 57, renderCost < 0.0055 { capacity = 100 }
            else { capacity = 80 }
        }

        mutating func rendered(at time: Double, cost: Double) {
            guard time.isFinite, time > (completed ?? 0) else { return }
            completed = time
            guard cost.isFinite, cost >= 0, cost < 0.016 else { pressure(at: time); return }
            renderCost += (cost - renderCost) * 0.12
        }

        private mutating func pressure(at time: Double) {
            if let lastBorrowed, (0...0.2).contains(time - lastBorrowed) {
                if time - max(lastHitch ?? -.infinity, lastRestart ?? -.infinity) < 5 { yielded = true }
                lastHitch = time
                self.lastBorrowed = nil
            }
            smoothSince = nil
            capacity = 0
            cooldown = time + 0.55
        }

        mutating func borrow(at now: Double) -> Bool {
            guard allowance(at: now) > 0 else { return false }
            lastBorrowed = now
            return true
        }

        func monitorIsSmooth(at now: Double) -> Bool {
            guard !yielded, now >= cooldown, let previous, let completed else { return false }
            return now - previous < 0.045 && now - completed < 0.045 && renderCost < 0.011
        }

        func allowance(at now: Double) -> Int {
            guard !yielded, let previous, let completed, let smoothSince,
                  now - previous < 0.040, now - completed < 0.040,
                  now - smoothSince >= 0.85 else { return 0 }
            return capacity
        }
    }

    private let sample = OSAllocatedUnfairLock(initialState: Sample())
    var yielded: Bool { sample.withLock { $0.yielded } }
    func monitorIsSmooth(at now: Double) -> Bool { sample.withLock { $0.monitorIsSmooth(at: now) } }
    var sharedFrames: Int { sample.withLock { $0.sharedFrames } }
    func setDisplayRate(_ hertz: Int) { sample.withLock { $0.setDisplayRate(hertz) } }
    func resetWindow() { sample.withLock { $0.resetWindow() } }
    func presented(at time: Double, shared: Bool = false) { sample.withLock { $0.presented(at: time, shared: shared) } }
    func rendered(at time: Double, cost: Double) { sample.withLock { $0.rendered(at: time, cost: cost) } }
    func allowance(at now: Double) -> Int { sample.withLock { $0.allowance(at: now) } }
    func borrow(at now: Double) -> Bool { sample.withLock { $0.borrow(at: now) } }
}
