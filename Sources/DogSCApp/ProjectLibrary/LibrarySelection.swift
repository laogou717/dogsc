import AppKit
import SwiftUI

/// The selection is scoped to the visible results, not the entire catalog.
/// Membership is keyed by the package even when the grid changes layout.
@MainActor @Observable
final class LibrarySelection {
    static let space = "library-projects"
    private(set) var ids = Set<String>()
    private(set) var rect: CGRect?
    private(set) var boxing = false
    @ObservationIgnored private(set) var order = [String]()
    @ObservationIgnored var clickCount = 1
    @ObservationIgnored var modifiers: NSEvent.ModifierFlags = []
    @ObservationIgnored private var anchor: String?
    @ObservationIgnored private var previous: Set<String> = []
    @ObservationIgnored private var previousAnchor: String?
    @ObservationIgnored private var additive = false
    @ObservationIgnored private var visited = [String: CGRect]()
    @ObservationIgnored var frames = [String: CGRect]() {
        didSet {
            guard let rect else { return }
            // Lazy grids recycle cells beyond the viewport. Keep the boxes
            // visited during this drag in document coordinates.
            visited.merge(frames, uniquingKeysWith: { _, latest in latest })
            update(rect)
        }
    }

    func show(_ order: [String]) {
        if self.order != order { cancel() }
        self.order = order
        ids.formIntersection(order)
        if let anchor, !ids.contains(anchor) { self.anchor = nil }
    }

    func clear() {
        finish()
        ids = []
        anchor = nil
    }

    func selectAll() {
        ids = Set(order)
        anchor = order.first
    }

    func select(_ id: String, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let first = anchor ?? order.first(where: ids.contains),
           let span = EditorRangeSelection.span(from: first, through: id, in: order) {
            ids = modifiers.contains(.command) ? ids.union(span) : span
            anchor = first
        } else if modifiers.contains(.command), ids.contains(id) {
            ids.remove(id)
            if anchor == id { anchor = nil }
        } else {
            if modifiers.contains(.command) { ids.insert(id) } else { ids = [id] }
            anchor = id
        }
    }

    func targets(for id: String) -> Set<String> { ids.contains(id) ? ids : [id] }

    func begin(additive: Bool) {
        boxing = true
        previous = ids
        previousAnchor = anchor
        self.additive = additive
        visited = frames
    }

    func update(_ box: CGRect) {
        if rect != box { rect = box }
        let hits = visited.compactMap { box.intersects($0.value) ? $0.key : nil }
        let value = additive ? previous.union(hits) : Set(hits)
        if ids != value { ids = value }
    }

    func finish() {
        if boxing { anchor = order.first(where: ids.contains) }
        boxing = false
        rect = nil
        visited.removeAll()
        previous.removeAll()
        previousAnchor = nil
    }

    func cancel() {
        guard boxing else { return }
        let oldAnchor = previousAnchor
        ids = previous
        finish()
        anchor = oldAnchor
    }
}

struct LibraryItemFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct LibrarySelectionBox: View {
    let selection: LibrarySelection
    var body: some View {
        if let rect = selection.rect {
            RoundedRectangle(cornerRadius: 4)
                .fill(EditorTheme.selectionWash)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(EditorTheme.accent, lineWidth: 1))
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// The scroll view owns its empty space and can clip or recycle the original
/// cell. Track a blank press against the grid's document space for its lifetime.
struct LibrarySelectionInput: NSViewRepresentable {
    let selection: LibrarySelection
    let drag: LibraryProjectDrag
    let navigation: LibraryNavigation
    let onSwipe: (InspectorSwipeEvent) -> Void
    let focusResults: () -> Void
    let onOpen: (String) -> Void

    func makeNSView(context: Context) -> Input {
        let view = Input()
        view.config = self
        return view
    }

    func updateNSView(_ view: Input, context: Context) { view.config = self }
    static func dismantleNSView(_ view: Input, coordinator: ()) { view.stop() }

    final class Input: NSView {
        var config: LibrarySelectionInput?
        private var monitor: Any?
        private var origin: CGPoint?
        private var additive = false
        private var swipe = InspectorSwipe()
        private var scrollTask: Task<Void, Never>?
        private var pointer = CGPoint.zero
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) {
                [weak self] event in
                guard let self, let config, let window, event.window === window,
                      window.attachedSheet == nil, NSApp.modalWindow == nil else { return event }
                return handle(event, config) ? nil : event
            }
            NotificationCenter.default.addObserver(self, selector: #selector(cancel),
                name: NSWindow.didResignKeyNotification, object: window)
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self)
            cancel()
        }

        @objc private func cancel() {
            scrollTask?.cancel()
            scrollTask = nil
            if origin != nil { config?.selection.cancel() }
            origin = nil
            swipe = InspectorSwipe()
        }

        private func handle(_ event: NSEvent, _ config: LibrarySelectionInput) -> Bool {
            let selection = config.selection
            if event.type == .keyDown {
                guard !config.drag.isDragging, !(window?.firstResponder is NSTextView),
                      !event.targetsPresentedContent else { return false }
                let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
                if event.keyCode == 53, origin != nil || !selection.ids.isEmpty {
                    if origin != nil { cancel() } else { selection.clear() }
                    return true
                }
                guard origin == nil else { return false }
                if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
                    selection.selectAll()
                    return true
                }
                if flags.isEmpty, [36, 76].contains(event.keyCode), selection.ids.count == 1, let id = selection.ids.first {
                    if !event.isARepeat { config.onOpen(id) }
                    return true
                }
                return false
            }
            let point = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseDown {
                cancel()
                // A refresh can remove the dragged cell before SwiftUI gets
                // its gesture end. A fresh press always starts a new gesture.
                if config.drag.isDragging { config.drag.reset() }
                selection.clickCount = event.clickCount
                selection.modifiers = event.modifierFlags
                guard let clip = enclosingScrollView?.contentView,
                      clip.bounds.contains(clip.convert(event.locationInWindow, from: nil)),
                      !(window?.contentView?.hitTest(event.locationInWindow) is NSScroller),
                      point.y >= -14, !config.drag.isDragging else { return false }
                config.focusResults()
                guard !selection.frames.values.contains(where: { $0.contains(point) }) else { return false }
                origin = point
                additive = !event.modifierFlags.intersection([.shift, .command]).isEmpty
                return false
            }
            guard let start = origin, !config.drag.isDragging else { return false }
            pointer = event.locationInWindow
            let dx = point.x - start.x, dy = point.y - start.y
            if selection.boxing || hypot(dx, dy) >= 4 {
                let box = box(from: start, to: point)
                // A horizontal sweep entirely in empty space can still go
                // back/forward. Once it touches a project, lock to selection.
                if !selection.boxing && !additive && abs(dy) <= 8 &&
                    !selection.frames.values.contains(where: { box.intersects($0) }) &&
                    (dx > 0 ? config.navigation.canGoBack : config.navigation.canGoForward) {
                    if let update = swipe.update(x: dx, y: dy, width: 360, time: event.timestamp,
                                                back: config.navigation.canGoBack, forward: config.navigation.canGoForward) {
                        config.onSwipe(update)
                    }
                } else {
                    if !selection.boxing {
                        if let end = swipe.end(at: event.timestamp, cancelled: true) { config.onSwipe(end) }
                        selection.begin(additive: additive)
                    }
                    selection.update(box)
                    updateScrolling()
                }
            }
            if event.type == .leftMouseUp {
                if selection.boxing { selection.finish() }
                else if let end = swipe.end(at: event.timestamp) { config.onSwipe(end) }
                else if !additive { selection.clear() }
                cancel()
            }
            return false
        }

        private func box(from a: CGPoint, to b: CGPoint) -> CGRect {
            CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: max(1, abs(a.x-b.x)), height: max(1, abs(a.y-b.y)))
        }

        private func updateScrolling() {
            guard scrollTask == nil, let clip = enclosingScrollView?.contentView else { return }
            let y = clip.convert(pointer, from: nil).y
            guard y < clip.bounds.minY + 18 || y > clip.bounds.maxY - 18 else { return }
            scrollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, let self else { return }
                    guard self.scrollStep() else { self.scrollTask = nil; return }
                }
            }
        }

        private func scrollStep() -> Bool {
            guard let start = origin, let selection = config?.selection, selection.boxing,
                  let scroll = enclosingScrollView, let doc = scroll.documentView, doc.isFlipped else { return false }
            let clip = scroll.contentView, visible = scroll.documentVisibleRect
            let y = doc.convert(pointer, from: nil).y
            let delta = max(-18, min(0, y - visible.minY - 18)) + min(18, max(0, y - visible.maxY + 18))
            let next = min(max(0, doc.bounds.height - visible.height), max(0, visible.minY + delta))
            guard abs(next - visible.minY) >= 0.5 else { return false }
            clip.scroll(to: CGPoint(x: visible.minX, y: next))
            scroll.reflectScrolledClipView(clip)
            selection.update(box(from: start, to: convert(pointer, from: nil)))
            return true
        }
    }
}
