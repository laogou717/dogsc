import Foundation
import QuartzCore

/// The editor grants short leases. If its event loop stalls or the preview
/// falls behind, the utility queue stops submitting frames without waiting for
/// another UI callback. Foreground exports never have a pacer.
final class ExportPreparationPacer: @unchecked Sendable {
    enum Budget: Equatable {
        case paused
        case spare(Int)
        case idle
    }

    private let condition = NSCondition()
    private var currentReview: PlaybackPreparation?
    private var followingDisplay = false
    private var waiting = false
    private var through = 0.0
    private var resumeAfter: Double
    private var nextFrame = 0.0
    private var playing = false
    private var idleOnly = false
    private enum PartState { case inactive, writing, closing }
    private var partState = PartState.inactive
    private var handedToExport = false
    var exportOwnsCheckpoint: Bool { condition.withLock { handedToExport } }

    /// Only a background picture section can be shortened. Never shorten an
    /// audio mix, a prepared movie assembly or a user-requested export.
    struct Yielded: Error {}
    var checkpointRequested: Bool { condition.withLock { partState == .closing } }

    func beginPart() { condition.withLock { partState = .writing } }
    func endPart() { condition.withLock { partState = .inactive } }

    func requestCheckpoint(forExport: Bool = false) -> Bool {
        condition.withLock {
            guard partState != .inactive else { return false }
            if forExport { handedToExport = true }
            partState = .closing
            condition.broadcast()
            return true
        }
    }

    init(now: Double = CACurrentMediaTime(), review: PlaybackPreparation? = nil) {
        currentReview = review
        resumeAfter = now + (review == nil ? 1.5 : 0.85)
    }

    var review: PlaybackPreparation? { condition.withLock { currentReview } }
    var displayReview: PlaybackPreparation? { condition.withLock { followingDisplay ? currentReview : nil } }
    var waitingForSection: Bool { condition.withLock { waiting } }
    var requiresIdle: Bool { condition.withLock { idleOnly } }

    /// A seek retires the monitor clock and every picture lent to it, but
    /// doesn't change the export snapshot. A short hardware-only section can
    /// finish on a new lease without following the old clock across the seek.
    func replaceReview(_ next: PlaybackPreparation?, at now: Double = CACurrentMediaTime()) {
        condition.withLock {
            guard currentReview !== next else { return }
            currentReview?.stop()
            currentReview = next
            followingDisplay = false
            through = 0
            nextFrame = 0
            resumeAfter = max(resumeAfter, now + 0.85)
            condition.broadcast()
        }
    }

    func yieldToInteraction(at now: Double = CACurrentMediaTime()) {
        condition.lock()
        currentReview?.load.resetWindow()
        resumeAfter = max(resumeAfter, now + 0.85)
        through = 0
        condition.broadcast()
        condition.unlock()
    }

    /// Called on the editor's main loop. A missed heartbeat automatically
    /// expires the lease, even when previewing is paused.
    func pulse(playing: Bool, busy: Bool, at now: Double = CACurrentMediaTime()) {
        condition.lock()
        defer { condition.unlock() }
        if self.playing != playing {
            self.playing = playing
            resumeAfter = max(resumeAfter, now + 0.85)
        }
        if busy || (through > 0 && now > through) {
            currentReview?.load.resetWindow()
            resumeAfter = max(resumeAfter, now + 0.85)
        }
        through = busy ? 0 : now + 0.175
        condition.broadcast()
    }

    private func budgetLocked(at now: Double) -> Budget {
        guard now < through, now >= resumeAfter else { return .paused }
        guard playing else { return currentReview == nil ? .idle : .paused }
        guard !idleOnly, let review = currentReview, review.position != nil else { return .paused }
        let frames = review.load.allowance(at: now)
        return frames > 0 ? .spare(frames) : .paused
    }

    func budget(at now: Double = CACurrentMediaTime()) -> Budget {
        condition.lock()
        defer { condition.unlock() }
        return budgetLocked(at: now)
    }

    /// A worker that can use WebKit, software encoding or audio packing
    /// must never borrow a playback lease, even in the middle of a seek.
    func requireIdle(_ value: Bool) {
        condition.lock()
        idleOnly = value
        if value { followingDisplay = false }
        condition.broadcast()
        condition.unlock()
    }

    func waitForBudget() async throws {
        while budget() == .paused {
            try await Task.sleep(for: .milliseconds(80))
        }
        try Task.checkCancellation()
    }

    /// Re-evaluate the missing intervals after each closed section. On a
    /// tight budget stay local. With headroom, use a cached stretch to fill
    /// earlier holes or work ahead. Only a nearby, shareable section needs
    /// the producer lead limit used by the preview's surface ring.
    enum Section: Equatable {
        case render(Int)
        case wait
        case done
    }

    func section(in pending: [PreparedVideoPlan.Part], canvas: CGSize, duration: Double, at now: Double) -> Section {
        condition.withLock {
            followingDisplay = false
            guard !pending.isEmpty else { return .done }
            switch budgetLocked(at: now) {
            case .paused: return .wait
            case .idle: return .render(0)
            case .spare(let rate):
                guard let pass = currentReview, let time = pass.position else { return .wait }
                guard time < duration else { return .done }
                let near = time + 0.35
                if var next = pending.firstIndex(where: { $0.span.range.end > time }),
                   pending[next].span.range.start <= near {
                    let shareable = pass.canDisplay(width: canvas.width, height: canvas.height)
                    let span = pending[next].span
                    // Starting far behind the playhead makes both renderers
                    // do the same work for several seconds. Join the next
                    // contiguous section instead. Keep this one for backfill.
                    if shareable, rate >= 60, time - span.range.start > 0.45,
                       next + 1 < pending.count,
                       pending[next + 1].span.firstFrame == span.firstFrame + span.frameCount,
                       pending[next + 1].span.range.start - time < 2.1 {
                        next += 1
                        guard pending[next].span.range.start <= near else { return .wait }
                    }
                    followingDisplay = shareable
                    return .render(next)
                }
                return rate >= 60 ? .render(0) : .wait
            }
        }
    }

    func nextSection(in pending: [PreparedVideoPlan.Part], canvas: CGSize, duration: Double) async throws -> Int? {
        defer { condition.withLock { waiting = false } }
        while true {
            try Task.checkCancellation()
            switch section(in: pending, canvas: canvas, duration: duration, at: CACurrentMediaTime()) {
            case .render(let index): return index
            case .done: return nil
            case .wait:
                condition.withLock { waiting = true }
                try await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    /// Packing a whole movie can write a lot of data. Allow this last pass
    /// only after a continuous pause in editing, never on spare preview frames.
    func readyToPack(at now: Double = CACurrentMediaTime()) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return budgetLocked(at: now) == .idle && now >= resumeAfter + 4
    }

    func waitForSustainedIdle() async throws {
        requireIdle(true)
        while !readyToPack() { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
    }

    var inFlightLimit: Int { budget() == .idle ? 2 : 1 }

    /// Only the background writer's dispatch queue can block here. On a
    /// pause it drains earlier frames before waiting. Never "catch up" by
    /// bursting all the frames skipped during a drag.
    func waitForFrame(_ cancellation: ExportCancellationLatch, outputTime: Double? = nil) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !cancellation.isRequested, partState != .closing {
            let now = CACurrentMediaTime()
            var delay = 0.020
            switch budgetLocked(at: now) {
            case .idle:
                nextFrame = 0
                return true
            case .spare(let fps):
                if followingDisplay, let outputTime, let limit = currentReview?.limit, outputTime - limit > 0.000_001 {
                    delay = min(delay, max(0.001, outputTime - limit))
                } else if now < nextFrame {
                    delay = min(delay, nextFrame - now)
                } else if currentReview?.load.borrow(at: now) == true {
                    let interval = 1 / Double(fps)
                    nextFrame = max(now, nextFrame + interval)
                    return true
                }
            case .paused: break
            }
            if let review = currentReview, outputTime != nil, delay < 0.020 {
                condition.unlock()
                review.waitForDisplay(upTo: delay)
                condition.lock()
            } else {
                _ = condition.wait(until: Date(timeIntervalSinceNow: delay))
            }
        }
        return false
    }
}
