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
    private var resizingWindow: (zoom: CGFloat, leadingFraction: CGFloat)?
    private var commit: ((CGFloat, ClosedRange<CGFloat>) -> Void)?
    var isProjecting: Bool { projection != nil }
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

    func startProjection(scene: @autoclosure () -> TimelineScaleScene,
                         windowZoom: CGFloat? = nil,
                         commit: @escaping (CGFloat, ClosedRange<CGFloat>) -> Void) {
        if projection == nil {
            let view = TimelineScaleProjection(scene: scene())
            addSubview(view)
            projection = view
            host.alphaValue = 0
            self.commit = commit
        }
        settleTask?.cancel()
        if let windowZoom {
            let offset = projectedOffset ?? enclosingScrollView?.documentVisibleRect.minX ?? 0
            resizingWindow = (windowZoom, offset / max(1, mediaWidth))
            updateWindowViewport()
            return
        }
        settleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(115)) } catch { return }
            self?.endProjection()
        }
    }

    /// The controller keeps the same time scale while the window changes
    /// width. Use the actual clip bounds, including the first frame that is
    /// wider than the old document. Do not stretch text or waveform height.
    func updateWindowViewport() {
        guard let resizingWindow, let clip = enclosingScrollView?.contentView else { return }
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

    func presentProjection() {
        guard let projection, let target, let scroll = enclosingScrollView else { return }
        projection.update(viewport: scroll.documentVisibleRect, mediaWidth: target.width,
                          origin: mediaInset - target.offset)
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
        guard let projection else { return }
        let visible = enclosingScrollView?.timelineVisibleMediaRect ?? bounds
        let lower = min(max(visible.minX, 0), mediaWidth)
        let upper = min(max(visible.maxX, lower), mediaWidth)
        let destination = target
        settleTask?.cancel()
        settleTask = nil
        self.projection = nil
        resizingWindow = nil
        if !discard, let destination {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                commit?(destination.width, lower...upper)
                install(width: destination.width, offset: destination.offset)
                if flush {
                    // Only the document's hit regions must settle before this
                    // mouse event. The rest of the editor can update normally.
                    host.layoutSubtreeIfNeeded()
                    // A layout queued before the gesture (e.g. focus loss)
                    // can clamp a fresh pointer-down to the old scroll limit.
                    if let clip = enclosingScrollView?.contentView, abs(clip.bounds.minX - destination.offset) > 0.5 {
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
        (documentView as? NativeTimelineDocument)?.endProjection()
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
        onResolve: @escaping (NSScrollView?) -> Void,
        content: @autoclosure @escaping () -> Content
    ) {
        self.playbackController = playbackController
        resolveMediaWidth = mediaContentWidth
        self.duration = duration
        self.documentHeight = documentHeight
        self.onZoomEvent = onZoomEvent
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
        context.coordinator.onZoomEvent = onZoomEvent
        context.coordinator.mediaContentWidth = mediaContentWidth
        context.coordinator.duration = duration
        context.coordinator.configure(playbackController: playbackController)
        context.coordinator.resolve(scroll)
        DispatchQueue.main.async { [weak scroll] in onResolve(scroll) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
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
    let onPointer: (NSEvent, CGPoint) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.onPointer = context.environment.isEnabled ? onPointer : nil
    }

    final class InputView: NSView {
        var onPointer: ((NSEvent, CGPoint) -> Void)?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        // Always deliver the second press. Until mouse-up it may become a
        // scrub, even if AppKit already counts it as part of a double-click.
        override func mouseDown(with event: NSEvent) { forward(event) }
        override func mouseDragged(with event: NSEvent) { forward(event) }
        override func mouseUp(with event: NSEvent) { forward(event) }

        private func forward(_ event: NSEvent) {
            onPointer?(event, convert(event.locationInWindow, from: nil))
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
