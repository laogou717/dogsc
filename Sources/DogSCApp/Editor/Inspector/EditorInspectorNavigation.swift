import SwiftUI

/// These locations are relative to the stationary scroll viewport, including
/// the actual scroll offset, translated labels and any scope banner above it.
/// Scrolling updates the cache, never the view that owns the editor.
@MainActor @Observable
final class InspectorRowLocations {
    nonisolated static let space = "DogSC.Inspector.Source"
    @ObservationIgnored var centers: [EditorSettingsPage: CGPoint] = [:]
    @ObservationIgnored var tapped: EditorSettingsPage?

    // Only a real press can stage a single destination. The button still
    // owns activation, including cancellation when dragged outside.
    private(set) var pressed: EditorSettingsPage?
    @ObservationIgnored private var pending: EditorSettingsPage?

    func press(_ page: EditorSettingsPage, down: Bool) {
        guard down else {
            if pending == page { pending = nil }
            if pressed == page { pressed = nil }
            return
        }
        pending = page
        // Allow the pressed highlight to commit before laying out any controls.
        // A quick tap follows the ordinary open path without waiting on this.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pending == page else { return }
            self.pressed = page
        }
    }

    func start(for page: EditorSettingsPage, height: CGFloat) -> CGPoint? {
        guard tapped == page, let point = centers[page],
              point.y >= 48, point.y <= height else { return nil }
        return point
    }
}

/// Only the surface and header modifiers read the changing fraction.
/// A wheel event must not run the inspector's page builders or publish a
/// selection change. A cancelled swipe never visits another editor tool.
@MainActor @Observable
final class InspectorMotion {
    var fraction: CGFloat = 0
    var origin: CGPoint?
    var horizontal = false
    var width: CGFloat = 0

    var sheetOffset: CGFloat {
        horizontal ? 0 : (1 - fraction) * max(0, (origin?.y ?? 42) - 25)
    }
    @ObservationIgnored weak var monitor: EditorInspectorNavigationGestures.MonitorView?
}

private struct InspectorSurface<Content: View>: View {
    let motion: InspectorMotion
    let foreground: Bool
    var parked = false
    let content: Content

    var body: some View {
        // Geometry and alpha sample the same presented fraction as the title.
        // Only this wrapper changes, not the controls inside the scroll view.
        let p = parked ? 0 : motion.fraction
        let slide = !parked && motion.horizontal
        let x = slide ? (foreground ? 1 - p : -0.125 * p) * motion.width : 0
        let y = foreground && !parked ? motion.sheetOffset : 0
        // Keep the moving sheet opaque where it covers rows. Fading the
        // entire sheet would superimpose two sets of controls.
        let opaque = slide || motion.origin != nil
        let opacity = foreground ? (opaque ? 1 : p) : 1 - (slide ? 0.27 : 1) * p
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(EditorTheme.panelSurface)
            .background(alignment: .topLeading) {
                if foreground {
                    let side = motion.horizontal
                    LinearGradient(colors: [.clear, .black.opacity(0.085)],
                                   startPoint: side ? .leading : .top, endPoint: side ? .trailing : .bottom)
                        .frame(width: side ? 12 : nil, height: side ? nil : 12)
                        .offset(x: side ? -12 : 0, y: side ? 0 : -12)
                        .allowsHitTesting(false)
                }
            }
            // Isolate the moving surface so the native scroll content does
            // not need to be repainted for each translation of the panel.
            .compositingGroup()
            .offset(x: x, y: y)
            .opacity(parked ? 0 : Double(opacity))
    }
}

/// Keep the return control under the pointer even if a second click arrives
/// before the rising sheet has reached its resting position.
struct InspectorBackPosition: ViewModifier {
    let motion: InspectorMotion
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .offset(y: enabled ? -motion.sheetOffset : 0)
            .opacity(!enabled || motion.horizontal || motion.origin == nil ? 1 : Double(motion.fraction))
    }
}

/// Fade the contents inside the sheet, keeping the title and backing solid.
struct InspectorControlsReveal: ViewModifier {
    let motion: InspectorMotion
    let enabled: Bool

    func body(content: Content) -> some View {
        let reveal = enabled && !motion.horizontal && motion.origin != nil
        content.opacity(reveal ? Double(motion.fraction) : 1)
    }
}

/// The detail header is the moving text. No duplicate translated string,
/// screenshot, or separately animated title has to catch up with its page.
struct InspectorMovingTitle: ViewModifier {
    let motion: InspectorMotion
    let enabled: Bool

    func body(content: Content) -> some View {
        let origin = enabled && !motion.horizontal ? motion.origin : nil
        let remaining = origin == nil ? 0 : 1 - motion.fraction
        let leading = EditorInterfaceSpacing.inspectorInset + 26 - 6 + 8
        content
            .scaleEffect(1 - 0.25 * remaining, anchor: .leading)
            .offset(x: ((origin?.x ?? leading) - leading) * remaining)
    }
}

/// Put this behind the content instead of installing a competing drag
/// recognizer above sliders, editable numbers, charts or wallpaper thumbnails.
struct InspectorDragSpace: View {
    let motion: InspectorMotion
    @GestureState private var active = false
    @State private var drag = InspectorSwipe()

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 7, coordinateSpace: .global)
                .updating($active) { _, active, _ in active = true }
                .onChanged { value in
                    if let event = drag.update(x: value.translation.width, y: value.translation.height,
                                               width: motion.width, time: value.time.timeIntervalSinceReferenceDate) {
                        motion.monitor?.configuration?.onSwipe(event)
                    }
                }
                .onEnded { value in
                    if let event = drag.end(at: value.time.timeIntervalSinceReferenceDate) {
                        motion.monitor?.configuration?.onSwipe(event)
                    }
                })
            .onChange(of: active) { _, active in
                if !active, let event = drag.end(at: 0, cancelled: true) { motion.monitor?.configuration?.onSwipe(event) }
            }
    }
}

/// Keep up to two recently used frame pages through rapid back-and-forth
/// navigation. Other tools own editors and tasks that must leave immediately.
struct EditorInspectorNavigation<Surface: View>: View {
    let page: EditorSettingsPage?
    let forward: EditorSettingsPage?
    let canGoBack: Bool
    let keepOverview: Bool
    let segmentID: UUID?
    let motion: InspectorMotion
    let locations: InspectorRowLocations
    let onBack: () -> Void
    let onForward: () -> Void
    @ViewBuilder let surface: (EditorSettingsPage?) -> Surface

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mounted: EditorSettingsPage?
    @State private var covered = false
    @State private var recent: [EditorSettingsPage] = []
    @State private var tracking: InspectorSwipeDirection?
    @State private var ready = false

    /// A selected object uses the same column and scroll view, but it
    /// must not inherit a departing sheet or a pressed overview row.
    private struct Destination: Equatable {
        let page: EditorSettingsPage?
        let object: Bool
    }
    private var destination: Destination {
        Destination(page: page, object: !keepOverview && segmentID == nil)
    }
    private var front: EditorSettingsPage? {
        destination.object ? nil : (page ?? mounted ?? locations.pressed)
    }

    private var detailPages: [EditorSettingsPage] {
        let current = front.map { [$0] } ?? []
        guard !reduceMotion, keepOverview || segmentID != nil,
              front == nil || front?.frameTab != nil else { return current }
        return Array((current + recent.filter { $0 != front }).prefix(2))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if keepOverview || destination.object || !covered || !recent.isEmpty {
                    InspectorSurface(motion: motion, foreground: false,
                        content: surface(nil).coordinateSpace(name: InspectorRowLocations.space))
                        .allowsHitTesting(page == nil && tracking == nil)
                        .accessibilityHidden(page != nil || tracking != nil)
                        .transition(.identity)
                }
                ForEach(detailPages) { detail in
                    InspectorSurface(motion: motion, foreground: true, parked: detail != front,
                                     content: surface(detail))
                        .allowsHitTesting(page == detail)
                        .accessibilityHidden(page != detail)
                        .transition(.identity)
                }
            }
            .clipped()
            .onAppear {
                motion.width = proxy.size.width
                snap(to: page)
                ready = true
            }
            .onChange(of: proxy.size.width) { _, width in motion.width = width }
            .onChange(of: segmentID) { _, _ in recent = [] }
            .task(id: page) {
                // The task belongs to the current route. A reversal cancels
                // cleanup before it can tear down a newly visible editor.
                try? await Task.sleep(for: .milliseconds(1050))
                guard !Task.isCancelled else { return }
                recent = []
            }
            .onChange(of: destination) { previous, current in
                let old = previous.page, new = current.page
                guard !previous.object, !current.object, ready, !reduceMotion, old == nil || new == nil else {
                    recent = []
                    snap(to: new)
                    return
                }
                if let target = new ?? old, target.frameTab != nil {
                    recent = [target] + recent.filter { $0 != target }.prefix(1)
                } else {
                    recent = []
                }
                // The gesture has already put the two surfaces in position.
                if let target = new ?? old, !motion.horizontal {
                    motion.origin = locations.start(for: target, height: proxy.size.height)
                }
                tracking = nil
                animate(to: new)
            }
            .onChange(of: reduceMotion) { _, _ in recent = []; snap(to: page) }
            .onDisappear {
                motion.monitor?.cancelTransition()
                recent = []
                ready = false
            }
            .background {
                EditorInspectorNavigationGestures(
                    motion: motion, canGoBack: canGoBack, canGoForward: forward != nil,
                    canEscape: page != nil && !covered,
                    onBack: onBack, onForward: onForward, onSwipe: handleSwipe
                )
            }
        }
    }

    private func snap(to destination: EditorSettingsPage?) {
        motion.monitor?.cancelTransition()
        tracking = nil
        covered = destination != nil
        mounted = destination
        motion.horizontal = false
        motion.origin = nil
        motion.fraction = covered ? 1 : 0
    }

    private func animate(to destination: EditorSettingsPage?) {
        covered = false
        if let destination {
            if let mounted, mounted != destination { motion.fraction = 0 }
            mounted = destination
        }
        let start = motion.fraction
        let end: CGFloat = destination == nil ? 0 : 1
        let distance = Double(abs(end - start))
        guard let monitor = motion.monitor, distance > 0.001 else {
            snap(to: destination)
            return
        }
        let full = motion.origin.map { 0.335 + min(0.095, Double($0.y) * 0.00019) } ?? 0.19
        let duration = motion.horizontal ? 0.12 + 0.19 * distance : full * sqrt(distance)
        let curve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.21, y: 0.74),
                                    endControlPoint: UnitPoint(x: 0.18, y: 1))
        let began = CACurrentMediaTime()
        // Retarget the value actually on screen. Independent implicit animations
        // can finish on different frames when the scroll view is inserted late.
        monitor.startTransition { time in
            let phase = min(1, max(0, (time - began) / duration))
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if phase >= 1 {
                    snap(to: destination)
                } else {
                    motion.fraction = start + (end - start) * curve.value(at: phase)
                }
            }
        }
    }

    private func handleSwipe(_ event: InspectorSwipeEvent) {
        switch event {
        case let .progress(direction, amount):
            guard !reduceMotion else { return }
            if tracking == nil {
                guard covered == (page != nil), mounted == page else { return }
                switch direction {
                case .back: guard canGoBack, page != nil else { return }
                case .forward:
                    guard page == nil, let forward else { return }
                    mounted = forward
                }
                motion.monitor?.cancelTransition()
                tracking = direction
                motion.horizontal = true
                covered = false
            }
            guard direction == tracking else { return }
            motion.fraction = direction == .back ? 1 - amount : amount
        case let .ended(direction, commit):
            guard tracking == direction || reduceMotion || (canGoBack && page == nil) else { return }
            tracking = nil
            if commit {
                if direction == .back, canGoBack { onBack(); return }
                if direction == .forward, forward != nil { onForward(); return }
            }
            if motion.horizontal { animate(to: page) }
        }
    }
}
