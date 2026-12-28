import AppKit
import SwiftUI

struct AgentTimelineSurface: View {
    let activity: AgentTimelineActivity
    let scrollView: NSScrollView?
    let suspended: Bool
    let layout: () -> AgentTimelineLayout

    var body: some View {
        NativeAgentTimelineOverlay(activity: activity, scrollView: scrollView,
                                   layout: activity.needsLayout && !suspended ? layout() : nil,
                                   suspended: suspended)
    }
}

/// Lives in the playhead viewport. Draw last so the hairline never crosses
/// the label. Selection and the playback clock never observe these frames.
struct NativeAgentTimelineOverlay: NSViewRepresentable {
    let activity: AgentTimelineActivity
    let scrollView: NSScrollView?
    let layout: AgentTimelineLayout?
    let suspended: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> AgentTimelineOverlayView {
        AgentTimelineOverlayView(frame: .zero)
    }

    func updateNSView(_ view: AgentTimelineOverlayView, context: Context) {
        view.configure(activity: activity, scroll: scrollView, layout: layout,
                       suspended: suspended, reduceMotion: reduceMotion)
    }

    static func dismantleNSView(_ view: AgentTimelineOverlayView, coordinator: Void) {
        view.invalidate()
    }
}

@MainActor
final class AgentTimelineOverlayView: NSView, AgentTimelineFeedback {
    private weak var activity: AgentTimelineActivity?
    private weak var scroll: NSScrollView?
    private var geometry: AgentTimelineLayout?
    private var suspended = false
    private var reduceMotion = false
    private var focus = AgentTimelineFocus()
    private var wakeup: Task<Void, Never>?
    private var deadline: TimeInterval?
    private var observation: NSObjectProtocol?
    private var ink: AgentTimelineInk?
    private struct Paint: Equatable {
        let cue: AgentTimelineCue
        let projection: AgentTimelineLayout.Projection
        let bounds: CGRect
        let scale: CGFloat
        let dark: Bool
        let reduceMotion: Bool
    }
    private var painted: Paint?
    private var previousBounds: CGRect = .zero
    var isHighlighting: Bool { focus.current != nil }
    var showsLiveCuts: Bool {
        !suspended && !reduceMotion && !isHiddenOrHasHiddenAncestor && bounds.width > 2
            && window?.occlusionState.contains(.visible) == true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    func configure(activity: AgentTimelineActivity, scroll: NSScrollView?, layout: AgentTimelineLayout?,
                   suspended: Bool, reduceMotion: Bool) {
        let rebind = self.activity !== activity
        let newScroll = self.scroll !== scroll
        guard rebind || newScroll || geometry != layout || suspended != self.suspended ||
                reduceMotion != self.reduceMotion else { return }
        if rebind {
            invalidate()
            self.activity = activity
            activity.feedback = self
        }
        if newScroll || rebind {
            stopObserving()
            self.scroll = scroll
        }
        let resumed = self.suspended && !suspended
        self.suspended = suspended
        self.reduceMotion = reduceMotion
        geometry = layout
        // Manual gestures own this surface. Only resume operations that
        // are still active, never replay an old click after mouse-up.
        if suspended { leaveSurface() }
        else if rebind || resumed { advance() }
        else { displayFocus(geometryChanged: true) }
    }

    func receive(_ work: AgentTimelineWork) {
        guard !suspended, work.phase != .started else { return }
        let now = CACurrentMediaTime()
        focus.receive(work, now: now)
        advance(now: now)
    }

    private func advance(now: TimeInterval = CACurrentMediaTime()) {
        focus.advance(now: now, active: activity?.active ?? [])
        displayFocus(geometryChanged: false)
        guard deadline != focus.deadline else { return }
        wakeup?.cancel()
        deadline = focus.deadline
        guard let deadline else { wakeup = nil; return }
        wakeup = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline - CACurrentMediaTime())))
            guard let self, !Task.isCancelled else { return }
            self.deadline = nil
            self.advance()
            self.activity?.releaseLayoutIfIdle()
        }
    }

    private func displayFocus(geometryChanged: Bool) {
        guard !suspended, let cue = focus.current, let geometry, let layer else {
            if painted != nil {
                ink?.hide(immediately: suspended || reduceMotion)
                painted = nil
            }
            stopObserving()
            return
        }
        guard geometryChanged || cue != painted?.cue else { return }
        // The new layout and the bridge's commit can arrive in either order.
        // Retire old time marks immediately. Keep the pointer for the handoff
        // only during an edit, never after a manual undo or a cancelled tool.
        guard let projection = geometry.project(cue, width: bounds.width, offset: scroll?.timelineVisibleMediaRect.minX ?? 0) else {
            let waitingForCommit = activity?.active.contains {
                AgentTimelineWork.Action($0.method, completed: true)?.isCommit == true
            } ?? false
            let waitingForLayout = cue.kind.isCommit && cue.revision >= geometry.revision
            ink?.hide(immediately: true, handoff: !reduceMotion && (waitingForCommit || waitingForLayout))
            painted = nil
            stopObserving()
            return
        }
        if observation == nil, let clip = scroll?.contentView {
            clip.postsBoundsChangedNotifications = true
            observation = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.displayFocus(geometryChanged: true) }
            }
        }
        if ink == nil { ink = AgentTimelineInk(parent: layer) }
        let next = Paint(cue: cue, projection: projection, bounds: bounds, scale: window?.backingScaleFactor ?? 2,
                         dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                         reduceMotion: reduceMotion)
        // One edit can trigger several layout notifications. Reapplying the
        // same target without animation would cut the glide short.
        guard next != painted else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ink?.present(cue, projection: projection, bounds: bounds, scale: next.scale,
                         animate: !reduceMotion && cue != painted?.cue)
        }
        painted = next
    }

    override func layout() {
        super.layout()
        guard bounds != previousBounds else { return }
        previousBounds = bounds
        displayFocus(geometryChanged: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        displayFocus(geometryChanged: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        displayFocus(geometryChanged: true)
    }

    private func stopObserving() {
        if let observation {
            NotificationCenter.default.removeObserver(observation)
            self.observation = nil
        }
    }

    func clearFeedback() {
        focus = AgentTimelineFocus()
        wakeup?.cancel()
        wakeup = nil
        deadline = nil
        painted = nil
        ink?.hide(immediately: true)
        stopObserving()
    }

    private func leaveSurface() {
        // Cancelling the fade also cancels its scheduled release. Defer the
        // replacement release until SwiftUI has finished updating this view.
        if isHighlighting {
            Task { @MainActor [weak activity] in activity?.releaseLayoutIfIdle() }
        }
        clearFeedback()
    }

    func invalidate() {
        leaveSurface()
        if activity?.feedback === self { activity?.feedback = nil }
        activity = nil
        scroll = nil
    }
}
