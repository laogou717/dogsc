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
    /// May start at -12 at the first frame. Keep that offset for pointer math.
    var timelineVisibleMediaRect: CGRect {
        let inset = (documentView as? NativeTimelineDocument)?.mediaInset ?? 0
        return documentVisibleRect.offsetBy(dx: -inset, dy: 0)
    }

    /// The overview spans the distance between the two resting playhead
    /// positions. At fit it covers exactly the full edit, including at 4096×.
    var timelineOverviewRect: CGRect {
        let inset = (documentView as? NativeTimelineDocument)?.mediaInset ?? 0
        var visible = documentVisibleRect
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
    var mediaWidth: CGFloat { max(1, bounds.width - 2 * mediaInset) }

    init(host: NSView, size: CGSize, mediaInset: CGFloat = 0) {
        self.host = host
        self.mediaInset = mediaInset
        super.init(frame: CGRect(origin: .zero, size: size))
        autoresizesSubviews = false
        addSubview(host)
        host.frame = bounds
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if host.frame != bounds { host.frame = bounds }
    }
}

/// AppKit owns the horizontal viewport and document geometry. Scrolling never
/// enters SwiftUI ScrollView's synchronous commit/layout feedback path.
struct NativeEditorTimelineScrollView<Content: View>: NSViewRepresentable {
    let playbackController: EditorPlaybackController
    let documentWidth: CGFloat
    let mediaContentWidth: CGFloat
    let duration: TimeInterval
    let documentHeight: CGFloat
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
        documentWidth: CGFloat,
        mediaContentWidth: CGFloat? = nil,
        duration: TimeInterval,
        documentHeight: CGFloat,
        onResolve: @escaping (NSScrollView?) -> Void,
        content: @autoclosure @escaping () -> Content
    ) {
        self.playbackController = playbackController
        self.documentWidth = documentWidth
        self.mediaContentWidth = mediaContentWidth ?? documentWidth
        self.duration = duration
        self.documentHeight = documentHeight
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

        func resolve(_ scrollView: NSScrollView?) {
            resolvedScrollView = scrollView
        }

        func invalidate() {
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
                self.revealPlayheadIfOutsideViewport(
                    outputTime: playbackController.outputTime,
                    duration: self.duration
                )
            }
        }

        private func revealPlayheadIfOutsideViewport(
            outputTime: TimeInterval,
            duration: TimeInterval
        ) {
            guard let scrollView = resolvedScrollView,
                  outputTime.isFinite,
                  duration.isFinite,
                  duration > 0 else { return }
            let clipView = scrollView.contentView
            let viewportWidth = max(clipView.bounds.width, 1)
            let documentWidth = max(
                scrollView.documentView?.bounds.width ?? viewportWidth,
                viewportWidth
            )
            let mediaWidth = max(mediaContentWidth, 1)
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

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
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
        context.coordinator.mediaContentWidth = mediaContentWidth
        context.coordinator.duration = duration
        context.coordinator.configure(playbackController: playbackController)
        context.coordinator.resolve(scroll)
        DispatchQueue.main.async { [weak scroll] in onResolve(scroll) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.mediaContentWidth = mediaContentWidth
        context.coordinator.duration = duration
        context.coordinator.configure(playbackController: playbackController)
        if let window = scroll.window,
           window.inLiveResize || EditorWindowZoomState.isAnimating(window) {
            // Keep the existing timeline document live while the NSScrollView
            // viewport resizes smoothly at 0 ms; do not evaluate `content()`
            // until the resize finishes.
            return
        }
        guard let document = scroll.documentView as? NativeTimelineDocument,
              let host = document.host as? NSHostingView<NativeTimelineHostedContent<Content>> else { return }
        let size = CGSize(width: max(documentWidth, 1), height: max(documentHeight, 1))
        host.rootView = hostedContent(in: context)
        if document.frame.size != size { document.setFrameSize(size) }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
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
    var doubleClick: ((CGPoint) -> Void)? = nil
    let onPointer: (NSEvent.EventType, CGPoint) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.doubleClick = context.environment.isEnabled ? doubleClick : nil
        view.onPointer = context.environment.isEnabled ? onPointer : nil
    }

    final class InputView: NSView {
        var doubleClick: ((CGPoint) -> Void)?
        var onPointer: ((NSEvent.EventType, CGPoint) -> Void)?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
               let doubleClick {
                doubleClick(convert(event.locationInWindow, from: nil))
                return
            }
            forward(event)
        }
        override func mouseDragged(with event: NSEvent) { forward(event) }
        override func mouseUp(with event: NSEvent) { forward(event) }

        private func forward(_ event: NSEvent) {
            onPointer?(event.type, convert(event.locationInWindow, from: nil))
        }
    }
}
