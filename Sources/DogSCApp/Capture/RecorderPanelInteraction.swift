import AppKit
import SwiftUI

/// Native buttons own nearly all of the compact bar. Reserve an explicit
/// SwiftUI target for the root's WindowDragGesture instead of requiring the
/// user to find a few pixels between buttons. The shadow remains click-through.
struct RecorderDragGrip: View {
    var body: some View {
        HStack(spacing: 3) {
            dots
            dots
        }
        .foregroundStyle(RecorderStyle.faint)
        .frame(width: 22, height: 40)
        .contentShape(Rectangle())
        .help(appLocalized("拖动录制条"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("拖动录制条"))
        .accessibilityIdentifier("recorder.window-drag-grip")
    }

    private var dots: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().frame(width: 2, height: 2)
            }
        }
    }
}

/// Background SwiftUI regions must accept the first press just like the
/// recorder's native buttons. Otherwise an inactive panel consumes that press
/// to focus and its WindowDragGesture cannot start until the next attempt.
final class RecorderHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The window includes shadow drawing room, but only the visible island may
/// receive pointer input. NSView.hitTest alone cannot pass a click to another
/// process; change the window's acceptance before the next mouse-down instead.
@MainActor
final class RecorderPanelPointerRegion {
    private weak var window: NSWindow?
    private weak var islandView: NSView?
    private var enabled = false
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init(window: NSWindow) { self.window = window }

    func setIslandView(_ view: NSView?) {
        islandView = view
        refresh()
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if enabled, localMonitor == nil {
            let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp]
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.refresh() }
                return event
            }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        } else if !enabled {
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            localMonitor = nil
            globalMonitor = nil
        }
        refresh()
    }

    func refresh() {
        guard let window else { return }
        guard enabled, let islandView, islandView.window === window else {
            if !window.ignoresMouseEvents { window.ignoresMouseEvents = true }
            return
        }
        // Keep the recipient stable until a native control or window drag
        // receives its mouse-up, even if the pointer leaves the island.
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let mouseLocation = NSEvent.mouseLocation
        // Fast bounding-box short-circuit avoids coordinate conversion and
        // WindowServer IPC for 99% of global mouse movement outside the HUD.
        guard window.frame.contains(mouseLocation) else {
            if !window.ignoresMouseEvents { window.ignoresMouseEvents = true }
            return
        }
        let point = islandView.convert(window.convertPoint(fromScreen: mouseLocation), from: nil)
        let bounds = islandView.bounds
        let radius = min(RecorderStyle.islandRadius, min(bounds.width, bounds.height) / 2)
        let shouldIgnore = !Self.roundedRect(bounds, radius: radius, contains: point)
        if window.ignoresMouseEvents != shouldIgnore {
            window.ignoresMouseEvents = shouldIgnore
        }
    }

    private static func roundedRect(_ rect: CGRect, radius: CGFloat, contains point: CGPoint) -> Bool {
        guard rect.contains(point) else { return false }
        guard radius > 0 else { return true }
        let dx = max(rect.minX + radius - point.x, 0, point.x - (rect.maxX - radius))
        let dy = max(rect.minY + radius - point.y, 0, point.y - (rect.maxY - radius))
        return dx * dx + dy * dy <= radius * radius
    }
}

/// The same layout that draws the island supplies its pointer boundary. No
/// hard-coded setup width, screen polling, event swallowing or replay is used.
struct RecorderIslandInteractionRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> RecorderIslandInteractionView {
        RecorderIslandInteractionView()
    }

    func updateNSView(_ view: RecorderIslandInteractionView, context: Context) {
        view.refresh()
    }
}

final class RecorderIslandInteractionView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    override func layout() {
        super.layout()
        refresh()
    }

    func refresh() {
        (window as? RecorderPanel)?.setIslandInteractionView(self)
    }
}
