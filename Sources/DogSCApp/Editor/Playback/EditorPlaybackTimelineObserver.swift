import AppKit
import AVFoundation
import QuartzCore

struct EditorPlaybackTimelineSnapshot: Equatable {
    let outputTime: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    var isSeeking = false
    var allowsViewportReveal = true
}

@MainActor
protocol EditorPlaybackTimelineObserver: AnyObject {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot)
}

@MainActor
final class EditorPlaybackTimelineObserverHub {
    private final class WeakBox {
        weak var value: (any EditorPlaybackTimelineObserver)?

        init(_ value: any EditorPlaybackTimelineObserver) {
            self.value = value
        }
    }

    private var observers: [WeakBox] = []

    func add(
        _ observer: any EditorPlaybackTimelineObserver,
        current snapshot: EditorPlaybackTimelineSnapshot
    ) {
        remove(observer)
        observers.append(WeakBox(observer))
        observer.editorPlaybackTimelineDidUpdate(snapshot)
    }

    func remove(_ observer: any EditorPlaybackTimelineObserver) {
        observers.removeAll { $0.value == nil || $0.value === observer }
    }

    func publish(_ snapshot: EditorPlaybackTimelineSnapshot) {
        // Observers each wrap their layer changes in a CATransaction. Called
        // from the display link there is no enclosing transaction, so every
        // observer's commit was a top-level commit that ran AppKit's whole
        // display cycle over the window (measured: ~44% of the main thread
        // during playback). One enclosing transaction makes theirs nested:
        // the window commits once per tick.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var containsExpiredObserver = false
        for box in observers {
            if let observer = box.value {
                observer.editorPlaybackTimelineDidUpdate(snapshot)
            } else {
                containsExpiredObserver = true
            }
        }
        if containsExpiredObserver {
            observers.removeAll { $0.value == nil }
        }
    }
}

/// The audio timebase is authoritative for both the timeline and the renderer.
/// Sample at display time, without the renderer’s lookahead. A delayed UI turn
/// reads the current position once instead of draining a queue of old ticks.
@MainActor
final class EditorTimelineClock: NSObject {
    private weak var controller: EditorPlaybackController?
    private let clock: CMTimebase

    init(controller: EditorPlaybackController, clock: CMTimebase) {
        self.controller = controller
        self.clock = clock
    }

    static func start(for controller: EditorPlaybackController) -> CADisplayLink? {
        guard let player = controller.primaryPlayer as? AVPlayer,
              let clock = player.currentItem?.timebase, let screen = NSScreen.main else { return nil }
        let target = EditorTimelineClock(controller: controller, clock: clock)
        let link = screen.displayLink(target: target, selector: #selector(refresh(_:)))
        let rate = Float(PreviewAnimationCadence.framesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        return link
    }

    @objc private func refresh(_ sender: CADisplayLink) {
        guard controller != nil else { sender.invalidate(); return }
        sample()
    }

    func sample() {
        guard let controller, controller.isPlaying, !controller.primarySeekIsPending else { return }
        let position = CMTimebaseGetTime(clock).seconds
        let rate = CMTimebaseGetEffectiveRate(clock)
        if controller.repeatsPreview, controller.tickRepeatHead(at: position, rate: rate) { return }
        guard let time = EditorPlaybackClockPolicy.playbackTime(
            playerTime: position, rate: rate, duration: controller.duration) else { return }
        // Audio hardware may expose a running clock up to ~180 ms *before*
        // the requested start. A seek explicitly sets the new resting time.
        guard time >= controller.latestOutputTime else { return }
        controller.latestOutputTime = time
    }
}
