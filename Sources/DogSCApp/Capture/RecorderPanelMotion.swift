import AppKit
import QuartzCore

/// One native window, including during a size change. Each new request
/// starts at the actual intermediate frame, not at the previous destination.
@MainActor
final class RecorderPanelMotion: NSObject {
    private weak var panel: RecorderPanel?
    private var displayLink: CADisplayLink?
    private var watchdog: DispatchWorkItem?
    private var origin = CGRect.zero
    private var startTime: CFTimeInterval = 0
    private let duration: CFTimeInterval = 0.225
    private(set) var target: CGRect?

    func resize(_ window: RecorderPanel, to rect: CGRect, animated: Bool) {
        if target == rect, animated { return }
        cancel()
        guard window.frame != rect else { return }
        panel = window
        guard animated, window.isVisible, !RecorderMotion.reduces else {
            apply(rect)
            return
        }
        origin = window.frame
        target = rect
        startTime = CACurrentMediaTime()
        let clock = window.displayLink(target: self, selector: #selector(frame(_:)))
        displayLink = clock
        clock.add(to: .main, forMode: .common)
        let work = DispatchWorkItem { [weak self, weak clock] in
            guard let self, let clock, self.displayLink === clock else { return }
            self.settle()
        }
        watchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.10, execute: work)
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard link === displayLink, let target, panel?.isVisible == true else { cancel(); return }
        let elapsed = (CACurrentMediaTime() - startTime) / duration
        guard elapsed < 1, !RecorderMotion.reduces else { settle(); return }
        apply(RecorderIslandLayout.interpolate(from: origin, to: target, fraction: elapsed))
    }

    private func apply(_ rect: CGRect) {
        guard let panel, panel.frame != rect else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(rect, display: false, animate: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.invalidateShadow()
        CATransaction.commit()
    }

    func settle() {
        let rect = target
        cancel()
        if let rect { apply(rect) }
    }

    func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        watchdog?.cancel()
        watchdog = nil
        target = nil
    }
}
