import AppKit
import SwiftUI

/// The document has a short margin at either end. All time, trim and snap
/// calculations use media coordinates, where the first frame is still zero.
enum TimelineAxis {
    static let inset: CGFloat = 12
    static func mediaWidth(_ width: CGFloat) -> CGFloat { max(1, width - 2 * inset) }
    static func documentWidth(_ width: CGFloat) -> CGFloat { width + 2 * inset }
    static func mediaPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - inset, y: point.y) }
}

extension NSScrollView {
    /// The displayed rectangle while a zoom is in flight. Keep AppKit's
    /// layout stable until the gesture settles. Resizing the NSView hierarchy
    /// per display frame recomputes drag regions for the whole editor window.
    var timelineDocumentRect: CGRect {
        var result = documentVisibleRect
        if let offset = (documentView as? NativeTimelineDocument)?.projectedOffset {
            result.origin.x = offset
        }
        return result
    }

    /// May start at -12 at the first frame. Keep that offset for pointer math.
    var timelineVisibleMediaRect: CGRect {
        let inset = (documentView as? NativeTimelineDocument)?.mediaInset ?? 0
        return timelineDocumentRect.offsetBy(dx: -inset, dy: 0)
    }

    /// The overview spans the distance between the two resting playhead
    /// positions. At fit it covers exactly the full edit, including at 4096×.
    var timelineOverviewRect: CGRect {
        let inset = (documentView as? NativeTimelineDocument)?.mediaInset ?? 0
        var visible = timelineDocumentRect
        visible.size.width = max(1, visible.width - 2 * inset)
        return visible
    }
}

/// One document point is always one layout point, even mid-gesture. Zoom
/// changes the time-to-position mapping, never the scale of the hosted view.
final class NativeTimelineDocument: NSView {
    override var isFlipped: Bool { true }
    let host: NSView
    let mediaInset: CGFloat
    static let projectionChanged = Notification.Name("DogSCTimelineProjectionChanged")
    private var target: (width: CGFloat, offset: CGFloat)?
    fileprivate var projectedOffset: CGFloat? { target?.offset }
    // The transient projection and each resting row use identical label
    // metrics. Retain one bounded cache for the lifetime of this document.
    var lettering: TimelineDrawingView.Lettering?
    private var projection: TimelineScaleProjection?
    private var settleTask: Task<Void, Never>?
    private var adjustingSlider = false
    private var resizingWindow: (zoom: CGFloat, leadingFraction: CGFloat)?
    private var commit: ((CGFloat, ClosedRange<CGFloat>) -> Void)?
    var isProjecting: Bool { projection != nil }
    enum Motion {
        case pan
        case zoom
        case window(CGFloat)
    }
    private(set) var isPanning = false
    var beginPan: ((NativeTimelineDocument) -> Void)?
    var beginWindowZoom: ((NativeTimelineDocument) -> Void)?
    private var initialWindowWidth: CGFloat?
    var isZoomingWindow: Bool { initialWindowWidth != nil || resizingWindow != nil }
    var mediaWidth: CGFloat { target?.width ?? max(1, bounds.width - 2 * mediaInset) }

    init(host: NSView, size: CGSize, mediaInset: CGFloat = 0) {
        self.host = host
        self.mediaInset = mediaInset
        super.init(frame: CGRect(origin: .zero, size: size))
        autoresizesSubviews = false
        addSubview(host)
        host.frame = bounds
    }

    required init?(coder: NSCoder) { nil }

    // A stationary thumb is still a drag. Keep its filmstrip and hit map
    // until release, even if the user pauses and then changes direction.
    func setSliderEditing(_ editing: Bool) {
        guard adjustingSlider != editing else { return }
        adjustingSlider = editing
        if editing {
            settleTask?.cancel()
            settleTask = nil
        } else if resizingWindow == nil {
            endProjection()
        }
    }

    func startProjection(scene: @autoclosure () -> TimelineScaleScene,
                         motion: Motion = .zoom,
                         lastInput: ContinuousClock.Instant = .now,
                         commit: @escaping (CGFloat, ClosedRange<CGFloat>) -> Void) {
        let continuing = projection != nil
        if !continuing {
            let view = TimelineScaleProjection(scene: scene())
            addSubview(view)
            projection = view
            host.alphaValue = 0
            self.commit = commit
        }
        isPanning = false
        switch motion {
        case .pan:
            isPanning = true
            presentProjection()
            return
        case .window(let windowZoom):
            settleTask?.cancel()
            let offset = projectedOffset ?? enclosingScrollView?.documentVisibleRect.minX ?? 0
            resizingWindow = (windowZoom, offset / max(1, mediaWidth))
            return
        case .zoom:
            break
        }
        guard !adjustingSlider else { return }
        // At a reversal a wheel or pinch can stop producing deltas for
        // several frames. Keep one scene across that gap, but let a single
        // zoom step settle promptly. A press or pan still commits immediately.
        settle(after: .milliseconds(continuing ? 190 : 115), since: lastInput)
    }

    private func settle(after quietPeriod: Duration, since input: ContinuousClock.Instant = .now) {
        // Both waiting for the display tick and laying out its final frame
        // count towards the time since the user's last input.
        let deadline = input.advanced(by: quietPeriod)
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.endProjection()
        }
    }

    // Start drawing at the first real width change. A title-bar double
    // click need not first rebuild all the rows at their old width.
    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        guard let window, EditorWindowZoomState.activeTargetFrame(for: window) != nil else { return }
        initialWindowWidth = enclosingScrollView?.contentView.bounds.width
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        initialWindowWidth = nil
        if resizingWindow != nil {
            updateWindowViewport()
            endProjection()
        }
    }

    /// The controller keeps the same time scale while the window changes
    /// width. Use the actual clip bounds, including the first frame that is
    /// wider than the old document. Do not stretch text or waveform height.
    func updateWindowViewport() {
        guard let clip = enclosingScrollView?.contentView else { return }
        if let initialWindowWidth, initialWindowWidth != clip.bounds.width {
            self.initialWindowWidth = nil
            beginWindowZoom?(self)
        }
        guard let resizingWindow else { return }
        let width = TimelineAxis.mediaWidth(clip.bounds.width) * resizingWindow.zoom
        let offset = min(max(0, width * resizingWindow.leadingFraction),
                         max(0, TimelineAxis.documentWidth(width) - clip.bounds.width))
        if target?.width != width || target?.offset != offset {
            if frame.width < clip.bounds.width {
                setFrameSize(CGSize(width: clip.bounds.width, height: frame.height))
            }
            setViewport(width: width, offset: offset)
        }
    }

    /// Keep the projected origin and scale in one transaction for the filmstrip,
    /// playhead, hover pointer and overview. Decouple the viewport from the
    /// document, which can span millions of points at maximum zoom.
    func setViewport(width: CGFloat, offset: CGFloat) {
        if isProjecting {
            target = (width, offset)
            presentProjection()
            NotificationCenter.default.post(name: Self.projectionChanged, object: self)
        } else {
            install(width: width, offset: offset)
        }
    }

    /// Only replace lanes when a horizontal scroll leaves their buffer.
    /// The clamped range may omit one margin at either end of the edit.
    func projectPan(from previous: ClosedRange<CGFloat>, to visible: CGRect) -> Bool {
        guard !isProjecting, !isZoomingWindow, !adjustingSlider, window?.inLiveResize == false,
              previous.lowerBound != max(0, visible.minX),
              abs((previous.upperBound - previous.lowerBound) - visible.width) <= mediaInset + 0.5
        else { return false }
        beginPan?(self)
        return isPanning
    }

    func presentProjection() {
        guard let projection, let scroll = enclosingScrollView else { return }
        let visible = scroll.documentVisibleRect
        if isPanning {
            // AppKit still owns the horizontal offset. Draw against the
            // actual viewport so the first label stays pinned to its edge,
            // matching the editing rows when the native scroll ends.
            settle(after: .milliseconds(115))
            projection.update(viewport: visible, mediaWidth: mediaWidth, origin: mediaInset - visible.minX)
        } else if let target {
            projection.update(viewport: visible, mediaWidth: target.width, origin: mediaInset - target.offset)
        }
    }

    private func install(width: CGFloat, offset: CGFloat) {
        let size = CGSize(width: width + 2 * mediaInset, height: bounds.height)
        if frame.size != size { setFrameSize(size) }
        // A widening window can reach this size before the projection
        // commits. The hosted hit regions still have the original width.
        if host.frame != bounds { host.frame = bounds }
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: offset, y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
    }

    func endProjection(flush: Bool = false, discard: Bool = false) {
        adjustingSlider = false
        guard let projection else { return }
        let visible = enclosingScrollView?.timelineVisibleMediaRect ?? bounds
        let lower = min(max(visible.minX, 0), mediaWidth)
        let upper = min(max(visible.maxX, lower), mediaWidth)
        let destination = target
        let wasPanning = isPanning
        isPanning = false
        settleTask?.cancel()
        settleTask = nil
        self.projection = nil
        resizingWindow = nil
        if !discard, wasPanning || destination != nil {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                commit?(destination?.width ?? mediaWidth, lower...upper)
                if let destination { install(width: destination.width, offset: destination.offset) }
                if flush {
                    // Only the document's hit regions must settle before this
                    // mouse event. The rest of the editor can update normally.
                    host.layoutSubtreeIfNeeded()
                    // A layout queued before the gesture (e.g. focus loss)
                    // can clamp a fresh pointer-down to the old scroll limit.
                    if let destination, let clip = enclosingScrollView?.contentView,
                       abs(clip.bounds.minX - destination.offset) > 0.5 {
                        install(width: destination.width, offset: destination.offset)
                    }
                }
                target = nil
                // A gesture can finish back at precisely the initial width,
                // with no bounds notification to reset the native readouts.
                NotificationCenter.default.post(name: Self.projectionChanged, object: self)
            }
        }
        target = nil
        commit = nil
        host.alphaValue = 1
        projection.removeFromSuperview()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if !isProjecting, host.frame != bounds { host.frame = bounds }
    }
}

private final class TimelineViewportScrollView: NSScrollView {
    override func layout() {
        super.layout()
        (documentView as? NativeTimelineDocument)?.updateWindowViewport()
    }

    override func scrollWheel(with event: NSEvent) {
        // A wheel event that reaches AppKit is a pan, not a zoom.
        if let document = documentView as? NativeTimelineDocument, !document.isPanning {
            document.endProjection()
        }
        super.scrollWheel(with: event)
    }
}

/// AppKit owns the horizontal viewport and document geometry. Scrolling never
/// enters SwiftUI ScrollView's synchronous commit/layout feedback path.
struct NativeEditorTimelineScrollView<Content: View>: NSViewRepresentable {
    let playbackController: EditorPlaybackController
    private let resolveMediaWidth: () -> CGFloat
    private var mediaContentWidth: CGFloat { resolveMediaWidth() }
    private var documentWidth: CGFloat { TimelineAxis.documentWidth(mediaContentWidth) }
    let duration: TimeInterval
    let documentHeight: CGFloat
    typealias ZoomHandler = @MainActor (NSEvent, NSScrollView) -> NSEvent?
    let onZoomEvent: ZoomHandler
    let onWindowZoom: (NativeTimelineDocument) -> Void
    let onPan: (NativeTimelineDocument) -> Void
    let onResolve: (NSScrollView?) -> Void
    private let contentBuilder: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    /// The embedded hosting view receives a snapshot of the outer environment.
    /// Observe the appearance explicitly so changing it while the viewport is
    /// stationary updates the document as well as the surrounding controls.
    private func hostedContent(in context: Context) -> NativeTimelineHostedContent<Content> {
        var environment = context.environment
        environment.colorScheme = colorScheme
        return NativeTimelineHostedContent(content: contentBuilder, environment: environment)
    }

    init(
        playbackController: EditorPlaybackController,
        mediaContentWidth: @autoclosure @escaping () -> CGFloat,
        duration: TimeInterval,
        documentHeight: CGFloat,
        onZoomEvent: @escaping ZoomHandler,
        onWindowZoom: @escaping (NativeTimelineDocument) -> Void,
        onPan: @escaping (NativeTimelineDocument) -> Void,
        onResolve: @escaping (NSScrollView?) -> Void,
        content: @autoclosure @escaping () -> Content
    ) {
        self.playbackController = playbackController
        resolveMediaWidth = mediaContentWidth
        self.duration = duration
        self.documentHeight = documentHeight
        self.onZoomEvent = onZoomEvent
        self.onWindowZoom = onWindowZoom
        self.onPan = onPan
        self.onResolve = onResolve
        self.contentBuilder = content
    }

    @MainActor
    final class Coordinator: NSObject, EditorPlaybackTimelineObserver {
        weak var resolvedScrollView: NSScrollView?
        weak var playbackController: EditorPlaybackController?
        var mediaContentWidth: CGFloat = 1
        var duration: TimeInterval = 0
        private var previousIsPlaying: Bool?

        func configure(playbackController: EditorPlaybackController) {
            guard self.playbackController !== playbackController else { return }
            self.playbackController?.removeNativeTimelineObserver(self)
            previousIsPlaying = nil
            self.playbackController = playbackController
            playbackController.addNativeTimelineObserver(self)
        }

        // An onAppear monitor captures the first panel height forever. Keep
        // one monitor per viewport, but refresh its handler on every update
        // (including a resize while the document is not being laid out).
        private var monitor: Any?
        var onZoomEvent: ZoomHandler?

        func resolve(_ scrollView: NSScrollView) {
            resolvedScrollView = scrollView
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self, let scroll = self.resolvedScrollView,
                      let window = scroll.window, event.window === window,
                      let handle = self.onZoomEvent else { return event }
                return handle(event, scroll)
            }
        }

        func invalidate() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            onZoomEvent = nil
            playbackController?.removeNativeTimelineObserver(self)
            playbackController = nil
            resolvedScrollView = nil
            previousIsPlaying = nil
        }

        func editorPlaybackTimelineDidUpdate(
            _ snapshot: EditorPlaybackTimelineSnapshot
        ) {
            let previous = previousIsPlaying
            previousIsPlaying = snapshot.isPlaying
            // Initial attachment and ordinary clock ticks never move the
            // viewport. Only a real play/pause transition may reveal it.
            guard let previous, previous != snapshot.isPlaying,
                  snapshot.allowsViewportReveal,
                  let playbackController else { return }
            // Pause publishes its state before the final sampled time. Wait
            // until that synchronous operation finishes, then use the actual
            // stopped position rather than the preceding display refresh.
            DispatchQueue.main.async { [weak self, weak playbackController] in
                guard let self, let playbackController,
                      self.playbackController === playbackController else { return }
                self.resolvedScrollView?.revealTimelinePlayhead(
                    mediaContentWidth: self.mediaContentWidth,
                    outputTime: playbackController.outputTime,
                    duration: self.duration
                )
            }
        }

    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = TimelineViewportScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.scrollerInsets = NSEdgeInsets()
        let document = NSHostingView(rootView: hostedContent(in: context))
        document.sizingOptions = []
        scroll.documentView = NativeTimelineDocument(host: document,
            size: CGSize(width: max(documentWidth, 1), height: max(documentHeight, 1)),
            mediaInset: TimelineAxis.inset)
        (scroll.documentView as? NativeTimelineDocument)?.beginWindowZoom = onWindowZoom
        (scroll.documentView as? NativeTimelineDocument)?.beginPan = onPan
        context.coordinator.onZoomEvent = onZoomEvent
        context.coordinator.mediaContentWidth = mediaContentWidth
        context.coordinator.duration = duration
        context.coordinator.configure(playbackController: playbackController)
        context.coordinator.resolve(scroll)
        DispatchQueue.main.async { [weak scroll] in onResolve(scroll) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NativeTimelineDocument)?.beginWindowZoom = onWindowZoom
        (scroll.documentView as? NativeTimelineDocument)?.beginPan = onPan
        context.coordinator.onZoomEvent = onZoomEvent
        context.coordinator.mediaContentWidth = mediaContentWidth
        context.coordinator.duration = duration
        context.coordinator.configure(playbackController: playbackController)
        if scroll.window?.inLiveResize == true { return }
        guard let document = scroll.documentView as? NativeTimelineDocument,
              !document.isProjecting,
              let host = document.host as? NSHostingView<NativeTimelineHostedContent<Content>> else { return }
        let size = CGSize(width: max(documentWidth, 1), height: max(documentHeight, 1))
        // During a synchronous zoom commit ignore a layout produced with
        // the preceding document width. The pending layout has the new one.
        guard document.projectedOffset == nil || abs(document.mediaWidth - mediaContentWidth) <= 0.5 else { return }
        host.rootView = hostedContent(in: context)
        if document.frame.size != size { document.setFrameSize(size) }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? NativeTimelineDocument)?.beginWindowZoom = nil
        (scroll.documentView as? NativeTimelineDocument)?.beginPan = nil
        (scroll.documentView as? NativeTimelineDocument)?.endProjection(discard: true)
        coordinator.invalidate()
        scroll.documentView = nil
    }
}

private struct NativeTimelineHostedContent<Content: View>: View {
    // Read the lane models inside the hosted SwiftUI tree. Reading them in
    // updateNSView makes every focus change replace the document root, which
    // also invalidates all of its AppKit tracking areas and layout preferences.
    let content: () -> Content
    let environment: EnvironmentValues
    var body: some View { content().environment(\.self, environment) }
}

/// Stay in the scrolling document so AppKit converts mouse locations through
/// the live viewport (including zoom). A cancelled SwiftUI drag in another
/// view must not consume the next press or the playhead's mouse-up.
struct NativeTimelineRulerInput: NSViewRepresentable {
    let markers: ArraySlice<EditorRecordingMarker>
    let scale: CGFloat
    var visibleTimeRange: ClosedRange<TimeInterval>? = nil
    var optionHeld = false
    var selected: String? = nil
    var dragging: String? = nil
    let onSeek: (EditorRecordingMarker) -> Void
    let onRemove: (EditorRecordingMarker) -> Void
    let onClearAll: () -> Void
    var onRename: ((EditorRecordingMarker, String) -> Void)? = nil
    var addPreviewItems: ((NSMenu, EditorRecordingMarker) -> Void)? = nil
    let onPointer: (NSEvent, CGPoint, EditorRecordingMarker?) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.update(self, enabled: context.environment.isEnabled)
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) {
        view.clearPreview()
        view.input = nil
        view.nameField?.finish(save: false)
    }

    final class InputView: NSView {
        fileprivate var input: NativeTimelineRulerInput?
        private var buttons = [String: MarkerButton]()
        private weak var previewButton: MarkerButton?
        private var tracking: NSTrackingArea?
        private(set) var nameField: TimelineMarkerNameField?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard tracking == nil else { return }
            let area = NSTrackingArea(rect: .zero,
                options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            updatePreview(at: event.locationInWindow, option: event.modifierFlags.contains(.option))
        }
        override func mouseExited(with event: NSEvent) { clearPreview() }

        fileprivate func clearPreview() {
            previewButton?.previewSplit(false)
            previewButton = nil
        }

        // Use the very same hit-test as mouse-down, including the nearest
        // handle rule for overlapping ranges. Only one bookmark may react.
        private func updatePreview(at location: CGPoint, option: Bool) {
            guard option, let input, input.dragging == nil, nameField == nil,
                  visibleRect.contains(convert(location, from: nil)),
                  let hit = hitTest(superview?.convert(location, from: nil) ?? location) as? MarkerButton else {
                clearPreview()
                return
            }
            guard hit !== previewButton else { return }
            clearPreview()
            previewButton = hit
            hit.previewSplit(true)
        }

        // One ruler owns the visible controls. A zoom moves the surviving
        // buttons without rebuilding a SwiftUI button, overlay and menu per
        // occurrence. Repeated takes of the same mark need separate controls.
        func update(_ next: NativeTimelineRulerInput, enabled: Bool) {
            input = enabled ? next : nil
            guard !buttons.isEmpty || !next.markers.isEmpty || nameField != nil else { return }
            var current = [String: MarkerButton]()
            var ordered = [MarkerButton]()
            let clip = next.visibleTimeRange.map {
                (TimelineAxis.inset + CGFloat($0.lowerBound) * next.scale - 18)...(TimelineAxis.inset + CGFloat($0.upperBound) * next.scale + 18)
            }
            for index in next.markers.indices {
                let marker = next.markers[index]
                let id = marker.id
                let button = buttons.removeValue(forKey: id) ?? MarkerButton()
                // The draft is drawn last. Do not use its moving edges
                // as a layout constraint for the stationary captions.
                let moving = id == next.dragging
                let nextX = index + 1 < next.markers.endIndex && next.markers[index + 1].id != next.dragging
                    ? TimelineAxis.inset + next.markers[index + 1].outputTime * next.scale : .greatestFiniteMagnitude
                button.update(marker, x: TimelineAxis.inset + marker.outputTime * next.scale,
                              end: TimelineAxis.inset + marker.outputEnd * next.scale, nextX: nextX,
                              clip: clip,
                              enabled: enabled, selected: id == next.selected, dragging: moving)
                current[id] = button
                ordered.append(button)
            }
            buttons = current
            var controls: [NSView] = ordered
            if let field = nameField {
                if enabled, let button = current[field.item.id], button.marker?.marker == field.item.marker {
                    placeEditor(field, over: button)
                    controls.append(field.backdrop)
                    controls.append(field)
                } else {
                    field.finish(save: false)
                }
            }
            // Preserve front-to-back hit order for tightly spaced marks.
            if !subviews.elementsEqual(controls, by: { $0 === $1 }) { subviews = controls }
            // Option may change while the pointer is stationary.
            if next.optionHeld, let window, window.isKeyWindow {
                updatePreview(at: window.mouseLocationOutsideOfEventStream, option: true)
            } else { clearPreview() }
        }

        private func placeEditor(_ field: TimelineMarkerNameField, over button: MarkerButton) {
            field.place(in: button.strip, viewport: visibleRect)
        }

        fileprivate func rename(_ item: EditorRecordingMarker) {
            guard item.rangeLabel != nil, input?.onRename != nil, let button = buttons[item.id], let window else { return }
            clearPreview()
            nameField?.finish(save: true)
            let field = TimelineMarkerNameField(item: item)
            button.isRenaming = true
            field.onFinish = { [weak self, weak button] value in
                button?.isRenaming = false
                self?.nameField = nil
                if let value { self?.input?.onRename?(item, value) }
            }
            nameField = field
            addSubview(field.backdrop)
            addSubview(field)
            placeEditor(field, over: button)
            if window.makeFirstResponder(field) {
                field.currentEditor()?.selectAll(nil)
            } else { field.finish(save: false) }
        }

        // A later range can cross an earlier handle. Prefer the nearest
        // actual handle to the bar behind it, preserving z-order for ties.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            guard let front = hit as? MarkerButton, buttons.count > 1 else { return hit }
            let x = convert(point, from: superview).x
            var best = front
            var distance = front.distanceToHandle(x)
            for case let other as MarkerButton in subviews.reversed() where other !== front {
                let candidate = other.distanceToHandle(x)
                if candidate <= 9 && candidate < distance {
                    best = other
                    distance = candidate
                }
            }
            return best
        }

        // Always deliver the second press. Until mouse-up it may become a
        // scrub, even if AppKit already counts it as part of a double-click.
        override func mouseDown(with event: NSEvent) { forward(event) }
        override func mouseDragged(with event: NSEvent) { forward(event) }
        override func mouseUp(with event: NSEvent) { forward(event) }

        fileprivate func forward(_ event: NSEvent, marker: EditorRecordingMarker? = nil) {
            if event.type == .leftMouseDown {
                updatePreview(at: event.locationInWindow, option: event.modifierFlags.contains(.option))
            }
            input?.onPointer(event, convert(event.locationInWindow, from: nil), marker)
        }
    }

    /// Only the marker row owns these targets. The ruler and knob beneath
    /// remain usable even when the playhead lines up with a range boundary.
    final class MarkerButton: NSButton {
        fileprivate private(set) var marker: EditorRecordingMarker?
        private var renamePress: CGPoint?
        fileprivate private(set) var startX: CGFloat = 0
        private var endX: CGFloat = 0
        private var nextX: CGFloat = 0
        fileprivate var isRenaming = false {
            didSet { needsDisplay = true }
        }
        private(set) var showsSplitPreview = false
        private(set) var selected = false
        private var dragging = false
        private static let splitPreview = CGPoint(x: -2.75, y: 2.75)
        private static let splitDuration: CFTimeInterval = 0.16
        private var fromOffsets = CGPoint.zero
        private var toOffsets = CGPoint.zero
        private var started: CFTimeInterval = 0
        private var link: CADisplayLink?
        private var ruler: InputView? { superview as? InputView }
        private var caption: String?
        private var captionWidth: CGFloat = 0

        init() {
            super.init(frame: .zero)
            isBordered = false
            title = ""
            target = self
            action = #selector(seek)
            focusRingType = .exterior
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityHelp(appLocalized("⌥ 点击或拖动展开，双击范围改名"))
        }

        required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // Only the two painted caps move. The hit area, caption, source time
        // and the original grab point stay put until a real edit is committed.
        fileprivate func previewSplit(_ visible: Bool) {
            guard showsSplitPreview != visible else { return }
            showsSplitPreview = visible
            if startX == endX {
                transition(to: visible ? Self.splitPreview : .zero, animated: visible)
            }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }

        // Draw from elapsed time, even after the window missed display ticks.
        private var offsets: CGPoint {
            guard link != nil else { return toOffsets }
            let t = min(max((CACurrentMediaTime() - started) / Self.splitDuration, 0), 1)
            let remaining = CGFloat(pow(1 - t, 3))
            return CGPoint(x: toOffsets.x + (fromOffsets.x - toOffsets.x) * remaining,
                           y: toOffsets.y + (fromOffsets.y - toOffsets.y) * remaining)
        }

        private func transition(to target: CGPoint, animated: Bool, from initial: CGPoint? = nil) {
            let start = initial ?? offsets
            link?.invalidate()
            link = nil
            needsDisplay = true
            toOffsets = target
            guard animated, start != target, let window, window.occlusionState.contains(.visible),
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            fromOffsets = start
            started = CACurrentMediaTime()
            let clock = window.displayLink(target: self, selector: #selector(advanceSplit(_:)))
            link = clock
            clock.add(to: .main, forMode: .common)
        }

        @objc private func advanceSplit(_ clock: CADisplayLink) {
            needsDisplay = true
            if CACurrentMediaTime() - started >= Self.splitDuration {
                clock.invalidate()
                link = nil
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                link?.invalidate()
                link = nil
                toOffsets = .zero
                showsSplitPreview = false
            }
            super.viewWillMove(toWindow: newWindow)
        }

        func update(_ next: EditorRecordingMarker, x: CGFloat, end: CGFloat, nextX: CGFloat,
                    clip: ClosedRange<CGFloat>?,
                    enabled: Bool, selected: Bool, dragging: Bool) {
            if selected, !dragging, !self.dragging, let previousMark = marker,
               previousMark.marker.duration == nil, next.marker.duration != nil, end > x {
                // Animate a click-open from the original tip, also when
                // it opens to the left at the end of the program.
                let current = offsets
                let start = CGPoint(x: current.x + startX - x, y: current.y + endX - end)
                transition(to: .zero, animated: true, from: start)
            } else if (link != nil || offsets != .zero) && (dragging || x != startX || end != endX) {
                transition(to: .zero, animated: false)
            }
            if dragging {
                if !self.dragging { toolTip = nil }
            } else if self.dragging || marker?.marker != next.marker || marker?.outputTime != next.outputTime
                        || marker?.outputEnd != next.outputEnd {
                let timestamp = next.timestamp
                setAccessibilityLabel(next.label)
                setAccessibilityValue(timestamp)
                toolTip = next.rangeLabel.map { $0 + " · " + timestamp } ?? timestamp
            }
            marker = next
            // Do not recenter a moving name around changing time digits.
            let title = next.rangeLabel
            if title != caption {
                caption = title
                captionWidth = title.map { TimelineMarkerStrip.measure($0) } ?? 0
                needsDisplay = true
            }
            if isEnabled != enabled { isEnabled = enabled }
            if self.selected != selected || self.dragging != dragging {
                self.selected = selected
                setAccessibilitySelected(selected)
                self.dragging = dragging
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
            }

            // A range may last hours. Keep its backing store bounded by the
            // buffered viewport, without manufacturing handles at clip edges.
            let radius = TimelineMarkerStrip.hitRadius
            let left = min(end, max(x, clip?.lowerBound ?? x))
            let right = max(left, min(end, clip?.upperBound ?? end))
            let targetFrame = CGRect(x: left - radius, y: 0, width: radius * 2 + right - left,
                                     height: TimelineMarkerStrip.height)
            if frame != targetFrame || startX != x || endX != end || self.nextX != nextX {
                startX = x
                endX = end
                self.nextX = nextX
                frame = targetFrame
                needsDisplay = true
            }
        }

        fileprivate var strip: TimelineMarkerStrip {
            TimelineMarkerStrip(start: startX, end: endX, rightLimit: nextX)
        }

        fileprivate func distanceToHandle(_ x: CGFloat) -> CGFloat {
            min(abs(x - startX), abs(x - endX))
        }

        override func resetCursorRects() {
            guard isEnabled else { return }
            if showsSplitPreview { addCursorRect(bounds, cursor: .resizeLeftRight); return }
            addCursorRect(bounds, cursor: .openHand)
            if endX > startX {
                let inner = TimelineMarkerStrip.edgeHitWidth(span: endX - startX)
                for x in [startX, endX] where x >= frame.minX && x <= frame.maxX {
                    let edge = CGRect(x: x - frame.minX - (x == startX ? 6 : inner),
                                      y: 0, width: 6 + inner, height: bounds.height)
                    addCursorRect(edge, cursor: .resizeLeftRight)
                }
            }
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, let marker, let input = ruler?.input else { return false }
            input.onSeek(marker)
            return true
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let offset = offsets
            let geometry = TimelineMarkerStrip(start: startX - frame.minX + offset.x, end: endX - frame.minX + offset.y,
                                               rightLimit: nextX - frame.minX)
            let filled = selected || isRenaming || dragging
            let active = filled || showsSplitPreview
            let ink = active ? SkyInk.focus : SkyInk.body
            context.setAlpha(isEnabled ? 1 : 0.55)
            if dragging && geometry.isRange {
                // Mask underlying characters when the draft crosses a label.
                context.setFillColor(SkyInk.sheet.cgColor)
                context.fill(geometry.band.intersection(bounds))
            }
            if geometry.isRange {
                let wash = active ? SkyInk.action.withAlphaComponent(0.12) : SkyInk.title.withAlphaComponent(0.07)
                context.setFillColor(wash.cgColor)
                context.fill(geometry.band.intersection(bounds))
            }
            context.setFillColor((active ? SkyInk.focus : SkyInk.mark).cgColor)
            context.addPath(geometry.glyph(filled: filled))
            context.fillPath()
            guard !isRenaming, let caption else { return }
            // Anchor to the final interval. Wait until both caps have
            // cleared the whole name before revealing it during a split.
            let visible = visibleRect.offsetBy(dx: frame.minX, dy: 0)
            let rect = strip.textRect(width: captionWidth, visible: visible.minX...visible.maxX)
                .offsetBy(dx: -frame.minX, dy: 0)
            guard !rect.isEmpty, geometry.band.contains(rect) else { return }
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let font = TimelineMarkerStrip.font
            let text = NSAttributedString(string: caption, attributes: [.font: font, .foregroundColor: ink,
                                                                        .paragraphStyle: style])
            text.draw(in: CGRect(x: rect.minX, y: (rect.midY - text.size().height / 2).rounded(),
                                 width: rect.width, height: rect.height))
        }

        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }

        override func mouseDown(with event: NSEvent) {
            renamePress = event.clickCount == 2 && event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty
                ? event.locationInWindow : nil
            ruler?.forward(event, marker: marker)
        }
        override func mouseDragged(with event: NSEvent) {
            if let start = renamePress, EditorTimelineView.isTimelinePointerDrag(from: start, to: event.locationInWindow) {
                renamePress = nil
            }
            ruler?.forward(event, marker: marker)
        }
        override func mouseUp(with event: NSEvent) {
            ruler?.forward(event, marker: marker)
            if let start = renamePress, !EditorTimelineView.isTimelinePointerDrag(from: start, to: event.locationInWindow) {
                rename()
            }
            renamePress = nil
        }

        @objc private func rename() {
            guard let marker else { return }
            if endX > startX {
                ruler?.rename(marker)
            } else if !showsSplitPreview, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                // Echo the Option gesture without silently changing the point's duration.
                transition(to: .zero, animated: true, from: Self.splitPreview)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard isEnabled else { return nil }
            let menu = NSMenu()
            menu.addItem(withTitle: appLocalized("跳转到标记"), action: #selector(seek), keyEquivalent: "").target = self
            if endX > startX, ruler?.input?.onRename != nil {
                menu.addItem(withTitle: appLocalized("重命名标记"), action: #selector(rename), keyEquivalent: "").target = self
            }
            if endX > startX, let marker { ruler?.input?.addPreviewItems?(menu, marker) }
            menu.addItem(withTitle: appLocalized("删除录制标记"), action: #selector(remove), keyEquivalent: "").target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: appLocalized("清除所有标记"), action: #selector(clearAllMarkers), keyEquivalent: "").target = self
            return menu
        }

        @objc private func seek() {
            if let marker { ruler?.input?.onSeek(marker) }
        }
        @objc private func remove() {
            if let marker { ruler?.input?.onRemove(marker) }
        }
        @objc private func clearAllMarkers() {
            ruler?.input?.onClearAll()
        }
    }
}

extension NSScrollView {
    func revealTimelinePlayhead(
        mediaContentWidth: CGFloat,
        outputTime: TimeInterval,
        duration: TimeInterval
    ) {
        let scrollView = self
        guard outputTime.isFinite,
              duration.isFinite,
              duration > 0 else { return }
        (scrollView.documentView as? NativeTimelineDocument)?.endProjection()
        let clipView = scrollView.contentView
        let viewportWidth = max(clipView.bounds.width, 1)
        let documentWidth = max(
            scrollView.documentView?.bounds.width ?? viewportWidth,
            viewportWidth
        )
        let mediaWidth = max((scrollView.documentView as? NativeTimelineDocument)?.mediaWidth ?? mediaContentWidth, 1)
        let progress = min(max(outputTime / duration, 0), 1)
        let inset = (scrollView.documentView as? NativeTimelineDocument)?.mediaInset ?? 0
        let playheadX = inset + mediaWidth * CGFloat(progress)
        guard playheadX < clipView.bounds.minX + inset ||
              playheadX > clipView.bounds.maxX - inset else { return }
        let maximumOffset = max(documentWidth - viewportWidth, 0)
        let targetOffset = min(
            max(playheadX - viewportWidth / 2, 0),
            maximumOffset
        )
        guard abs(clipView.bounds.origin.x - targetOffset) > 0.5 else { return }
        clipView.scroll(
            to: NSPoint(x: targetOffset, y: clipView.bounds.origin.y)
        )
        scrollView.reflectScrolledClipView(clipView)
    }
}
