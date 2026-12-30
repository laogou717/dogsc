import AppKit
import SwiftUI

enum InspectorSwipeDirection: Equatable { case back, forward }
enum InspectorSwipeEvent: Equatable {
    case progress(InspectorSwipeDirection, CGFloat)
    case ended(InspectorSwipeDirection, Bool)
}

/// Horizontal direction is locked once, even when the user pulls back past
/// the start. Keep the original side until lift so a reversal means cancel.
struct InspectorSwipe {
    static let commitFraction: CGFloat = 0.48
    private var direction: InspectorSwipeDirection?
    private var rejected = false
    private var lastTime: TimeInterval?
    private var velocity: CGFloat = 0
    private var distance: CGFloat = 0
    private var progress: CGFloat = 0

    var tracking: Bool { direction != nil }

    mutating func update(x: CGFloat, y: CGFloat, width: CGFloat, time: TimeInterval,
                         back: Bool = true, forward: Bool = true) -> InspectorSwipeEvent? {
        guard !rejected else { return nil }
        if direction == nil {
            guard abs(x) + abs(y) >= 9 else { return nil }
            guard abs(x) > abs(y) * 1.5, x > 0 ? back : forward else {
                rejected = true
                return nil
            }
            direction = x > 0 ? .back : .forward
        }
        guard let direction else { return nil }
        let travel = max(0, direction == .back ? x : -x)
        if let lastTime, time > lastTime {
            velocity = (travel - distance) / CGFloat(max(time - lastTime, 0.005))
        }
        lastTime = time
        distance = travel
        progress = min(1, travel / max(1, width * 0.91))
        return .progress(direction, progress)
    }

    mutating func end(at time: TimeInterval, cancelled: Bool = false) -> InspectorSwipeEvent? {
        defer { self = .init() }
        guard let direction else { return nil }
        let speed = time - (lastTime ?? 0) < 0.105 ? velocity : 0
        let commit = !cancelled && speed > -460 && (progress >= Self.commitFraction || (distance >= 32 && speed > 550))
        return .ended(direction, commit)
    }
}

/// AppKit gives precise wheel phases and lets ordinary vertical scrolling
/// continue undisturbed. Mouse drags use the same state machine in empty space.
struct EditorInspectorNavigationGestures: NSViewRepresentable {
    let motion: InspectorMotion
    let canGoBack: Bool
    let canGoForward: Bool
    let canEscape: Bool
    let onBack: () -> Void
    let onForward: () -> Void
    let onSwipe: (InspectorSwipeEvent) -> Void
    var swipeWidth: CGFloat? = nil
    var reservesHorizontalScroll = false

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.configuration = self
        motion.monitor = view
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.configuration = nil
        view.stop()
    }

    final class MonitorView: NSView {
        var configuration: EditorInspectorNavigationGestures?
        private var monitor: Any?
        private var travel: CGFloat = 0
        private var vertical: CGFloat = 0
        private var swipe = InspectorSwipe()
        private var lastTick: CFTimeInterval?
        private var displayLink: CADisplayLink?
        private var tick: ((CFTimeInterval) -> Void)?

        // One clock per active transition, including reversals. No timer is
        // running while the inspector is at rest or tracking the user's hand.
        func startTransition(_ update: @escaping (CFTimeInterval) -> Void) {
            cancelTransition()
            guard let screen = window?.screen ?? NSScreen.main else {
                update(.infinity)
                return
            }
            tick = update
            let link = screen.displayLink(target: self, selector: #selector(advanceTransition(_:)))
            displayLink = link
            let rate = Float(max(1, screen.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
            link.add(to: .main, forMode: .common)
        }

        func cancelTransition() {
            displayLink?.invalidate()
            displayLink = nil
            tick = nil
            lastTick = nil
        }

        @objc private func advanceTransition(_ link: CADisplayLink) {
            guard link === displayLink else { return }
            if let diagnostics = EditorUpdateDiagnostics.shared {
                diagnostics.record(.inspectorInterval, since: lastTick)
                lastTick = diagnostics.start()
            }
            tick?(link.targetTimestamp)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .otherMouseUp, .keyDown]) { [weak self] event in
                guard let self, let config = self.configuration, let window = self.window,
                      event.window === window else { return event }
                if event.type == .keyDown {
                    guard event.keyCode == 53, config.canEscape, !event.isARepeat,
                          !(window.firstResponder is NSTextView), NSApp.modalWindow == nil,
                          !event.targetsPresentedContent else { return event }
                    config.onBack()
                    return nil
                }
                guard self.swipe.tracking || self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                return self.handle(event, config) ? nil : event
            }
        }

        func stop() {
            cancelTransition()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent, _ config: EditorInspectorNavigationGestures) -> Bool {
            if event.type == .otherMouseUp {
                if event.buttonNumber == 3, config.canGoBack { config.onBack(); return true }
                if event.buttonNumber == 4, config.canGoForward { config.onForward(); return true }
                return false
            }
            if config.reservesHorizontalScroll && !swipe.tracking { return false }
            guard event.hasPreciseScrollingDeltas, event.momentumPhase == [] else { return swipe.tracking }
            if event.phase == .began || event.phase == .mayBegin {
                if let end = swipe.end(at: event.timestamp, cancelled: true) { config.onSwipe(end) }
                travel = 0
                vertical = 0
            }
            if event.phase == .changed || event.phase == .began {
                travel += event.scrollingDeltaX
                vertical += abs(event.scrollingDeltaY)
                if let update = swipe.update(x: travel, y: vertical, width: config.swipeWidth ?? bounds.width, time: event.timestamp,
                                             back: config.canGoBack, forward: config.canGoForward) {
                    config.onSwipe(update)
                    return true
                }
            }
            if event.phase == .ended || event.phase == .cancelled {
                if let end = swipe.end(at: event.timestamp, cancelled: event.phase == .cancelled) {
                    config.onSwipe(end)
                    return true
                }
            }
            return swipe.tracking
        }
    }
}
