import AppKit
import QuartzCore

/// WindowServer owns the backing, corners and shadow together. Never resize
/// the editing view, animate an imitation of it, or switch shadows mid-flight.
@MainActor
final class WindowDissolve: NSObject {
    enum Direction {
        case enter, leave
        var duration: TimeInterval { self == .enter ? 0.18 : 0.15 }

        func value(at fraction: Double) -> CGFloat {
            let t = min(1, max(0, fraction))
            let remaining = 1 - t
            switch self {
            case .enter: return 1 - remaining * remaining * remaining * (1 + t)
            case .leave: return remaining * remaining * (1 + 2 * t)
            }
        }
    }

    private weak var window: NSWindow?
    private var from: CGFloat = 0
    private var direction = Direction.enter
    private var link: CADisplayLink?
    private var fallback: DispatchWorkItem?
    private var start: CFTimeInterval?
    private var onFinish: (() -> Void)?
    private var observers = [CheckedContinuation<Void, Never>]()
    var running: Bool { link != nil }
    var isLeaving: Bool { running && direction == .leave }

    func run(_ window: NSWindow, _ direction: Direction, animated: Bool = true, finish: (() -> Void)? = nil) {
        cancel()
        self.window = window
        self.direction = direction
        onFinish = finish
        let incoming = direction == .enter
        let animate = animated && !SpringMotion.reducesMotion && !window.isMiniaturized
            && !window.styleMask.contains(.fullScreen)
        if incoming {
            if !window.isVisible { window.alphaValue = animate ? 0 : 1 }
            window.ignoresMouseEvents = false
            window.contentView?.layoutSubtreeIfNeeded()
            window.makeKeyAndOrderFront(nil)
            window.displayIfNeeded()
        } else {
            window.ignoresMouseEvents = true
        }
        from = window.alphaValue
        guard animate, window.isVisible, let display = window.screen,
              incoming ? from < 1 : from > 0 else { complete(); return }
        // Start on the first real refresh after layout. Loading a large
        // project before that refresh cannot consume half of the transition.
        let clock = display.displayLink(target: self, selector: #selector(frame(_:)))
        link = clock
        clock.add(to: .main, forMode: .common)
        let watchdog = DispatchWorkItem { [weak self, weak clock] in
            guard let self, let clock, self.link === clock else { return }
            self.complete()
        }
        fallback = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + direction.duration + 0.16, execute: watchdog)
    }

    @objc private func frame(_ clock: CADisplayLink) {
        guard link === clock else { return }
        if start == nil { start = clock.targetTimestamp - min(clock.duration, 1 / 60) }
        let fraction = (clock.targetTimestamp - (start ?? clock.targetTimestamp)) / direction.duration
        guard fraction < 1 else { complete(); return }
        let alpha = direction.value(at: fraction)
        window?.alphaValue = direction == .enter ? from + (1 - from) * alpha : from * alpha
    }

    func settled() async {
        guard running else { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func cancel() {
        link?.invalidate()
        link = nil
        fallback?.cancel()
        fallback = nil
        start = nil
        onFinish = nil
        window = nil
        let pending = observers
        observers.removeAll()
        for observer in pending { observer.resume() }
    }

    func complete() {
        let end = onFinish
        if let window {
            if direction == .leave { window.orderOut(nil) }
            window.alphaValue = 1
            window.ignoresMouseEvents = false
        }
        cancel()
        end?()
    }
}
