import AppKit
import QuartzCore
import RecorderCore
import SwiftUI

/// The overview uses the full programme clock even when the viewport is only
/// a few seconds wide. Keep this observation out of the scroll/playhead path.
struct AgentTimelineOverviewMarks: View {
    let activity: AgentTimelineActivity
    let revision: UInt64
    let duration: Double
    @Environment(\.editorIsActive) private var editorIsActive

    var body: some View {
        if editorIsActive, let review = activity.overview, review.matches(revision: revision, duration: duration) {
            Canvas { context, size in
                for (index, span) in review.spans.enumerated() {
                    let x = size.width * span.start / duration
                    let w = max(3, size.width * (span.end - span.start) / duration)
                    let rect = CGRect(x: max(0, min(x - 1, size.width - w)), y: 0, width: w, height: 6)
                    let mark = Path(roundedRect: rect, cornerRadius: 1.5)
                    context.fill(mark, with: .color(EditorTheme.focus.opacity(index == review.spans.count - 1 ? 1 : 0.68)))
                }
            }
            .frame(height: 15)
            .overlay(alignment: .bottom) {
                if let survey = review.survey {
                    SurveyPulse().id(survey)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Start on the first whole-timeline read as well as subsequent reads.
    /// Keep a faint baseline until this turn ends or the timeline changes.
    private struct SurveyPulse: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var settled = false

        var body: some View {
            Capsule().fill(EditorTheme.focus).frame(height: 2.5)
                .opacity(reduceMotion || settled ? 0.45 : 1)
                .onAppear {
                    if !reduceMotion { withAnimation(.easeOut(duration: 1.25)) { settled = true } }
                }
        }
    }
}

/// Paths for committed content, a movable viewport and a separate playhead.
/// Only the latter two layers are touched during navigation.
struct NativeTimelineOverviewView: NSViewRepresentable {
    let scrollView: NSScrollView?
    let playbackController: EditorPlaybackController
    let duration: TimeInterval
    /// Width of the media axis (`[0, duration]`), excluding trailing drop padding.
    var contentWidth: CGFloat? = nil
    /// Where the effects are across the whole recording, in their lane colours.
    var markers: [EditorOverviewMarker] = []
    var resize: ((ClosedRange<CGFloat>, Bool) -> Void)? = nil

    func makeNSView(context: Context) -> NativeTimelineOverviewNSView {
        let view = NativeTimelineOverviewNSView()
        view.resize = resize
        view.configure(scrollView: scrollView, playbackController: playbackController, duration: duration, contentWidth: contentWidth, markers: markers)
        return view
    }

    func updateNSView(_ view: NativeTimelineOverviewNSView, context: Context) {
        view.resize = resize
        view.configure(scrollView: scrollView, playbackController: playbackController, duration: duration, contentWidth: contentWidth, markers: markers)
    }

    static func dismantleNSView(_ view: NativeTimelineOverviewNSView, coordinator: Void) {
        view.invalidate()
    }
}

@MainActor
final class NativeTimelineOverviewNSView: NSView {
    private weak var trackedScrollView: NSScrollView?
    private weak var playbackController: EditorPlaybackController?
    private var duration: TimeInterval = 0
    private var contentWidth: CGFloat?
    private var lastDisplayedOutputTime: TimeInterval?
    private var observationTokens: [NSObjectProtocol] = []
    private let trackLayer = CALayer()
    private let viewportLayer = CALayer()
    private let playheadLayer = CALayer()
    private var markers: [EditorOverviewMarker] = []
    private var markerLayers: [EditorTimelineHue: CAShapeLayer] = [:]
    private var markerSize: CGSize?
    private let grips = [CALayer(), CALayer()]
    private let dimmers = [CALayer(), CALayer()]
    private enum Drag {
        case seek
        case pan(TimelineOverviewGeometry, CGFloat)
        case resize(TimelineOverviewGeometry, TimelineOverviewGeometry.Part, CGFloat)
    }
    var resize: ((ClosedRange<CGFloat>, Bool) -> Void)?
    private var drag: Drag?
    private var geometry: TimelineOverviewGeometry?
    private var deactivation: NSObjectProtocol?
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var isPointerDown: Bool { drag != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        trackLayer.borderWidth = 0
        trackLayer.cornerRadius = 4
        trackLayer.masksToBounds = true
        trackLayer.isGeometryFlipped = true
        viewportLayer.borderWidth = 0
        viewportLayer.cornerRadius = 4
        playheadLayer.backgroundColor = EditorPlayheadColor.line.cgColor
        playheadLayer.cornerRadius = 0
        playheadLayer.shadowColor = NSColor.black.cgColor
        playheadLayer.shadowOpacity = 0
        playheadLayer.shadowRadius = 2
        layer?.addSublayer(trackLayer)
        for dimmer in dimmers { layer?.addSublayer(dimmer) }
        layer?.addSublayer(viewportLayer)
        for grip in grips {
            grip.cornerRadius = 3
            let notch = CALayer()
            notch.backgroundColor = NSColor.white.withAlphaComponent(0.94).cgColor
            notch.cornerRadius = 0.75
            grip.addSublayer(notch)
            layer?.addSublayer(grip)
        }
        layer?.addSublayer(playheadLayer)
        updateInteractionAppearance(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let deactivation { NotificationCenter.default.removeObserver(deactivation) }
        deactivation = nil
        guard let window else { endDrag(); return }
        deactivation = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.endDrag() } }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateInteractionAppearance(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        hoverTrackingArea = trackingArea
    }

    func invalidate() {
        endDrag()
        resize = nil
        if let deactivation { NotificationCenter.default.removeObserver(deactivation) }
        deactivation = nil
        observationTokens.forEach(NotificationCenter.default.removeObserver)
        observationTokens.removeAll(keepingCapacity: false)
        playbackController?.removeNativeTimelineObserver(self)
        trackedScrollView = nil
        playbackController = nil
    }

    func configure(
        scrollView: NSScrollView?,
        playbackController: EditorPlaybackController,
        duration: TimeInterval,
        contentWidth: CGFloat? = nil,
        markers: [EditorOverviewMarker] = []
    ) {
        let clampedDuration = max(duration, 0)
        let unchanged = trackedScrollView === scrollView
            && self.playbackController === playbackController
            && self.duration == clampedDuration
            && self.contentWidth == contentWidth
            && self.markers == markers
        guard !unchanged else { return }
        self.contentWidth = contentWidth
        if markers != self.markers {
            self.markers = markers
            markerSize = nil
        }
        if self.playbackController !== playbackController || trackedScrollView !== scrollView ||
            self.duration != clampedDuration { endDrag() }
        if self.playbackController !== playbackController {
            self.playbackController?.removeNativeTimelineObserver(self)
            playbackController.addNativeTimelineObserver(self)
        }
        self.playbackController = playbackController
        self.duration = clampedDuration
        if trackedScrollView !== scrollView { observe(scrollView) }
        updateLayers()
    }

    private func observe(_ scrollView: NSScrollView?) {
        observationTokens.forEach(NotificationCenter.default.removeObserver)
        observationTokens.removeAll(keepingCapacity: true)
        trackedScrollView = scrollView
        guard let scrollView else { return }

        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        observationTokens.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateLayers() }
        })
        if let documentView = scrollView.documentView {
            documentView.postsFrameChangedNotifications = true
            for name in [NSView.frameDidChangeNotification, NativeTimelineDocument.projectionChanged] {
                observationTokens.append(NotificationCenter.default.addObserver(
                    forName: name,
                    object: documentView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateLayers() }
                })
            }
        }
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    private func updateMarkers() {
        let size = trackLayer.bounds.size
        guard markerSize != size else { return }
        markerSize = size
        // At most one layer per hue, even on a two-hour transcript.
        var paths: [EditorTimelineHue: CGMutablePath] = [:]
        for marker in markers {
            let path = paths[marker.hue] ?? CGMutablePath()
            path.addRect(marker.rect(in: trackLayer.bounds))
            paths[marker.hue] = path
        }
        for hue in EditorTimelineHue.allCases {
            guard let path = paths[hue] else {
                markerLayers.removeValue(forKey: hue)?.removeFromSuperlayer()
                continue
            }
            let mark = markerLayers[hue] ?? CAShapeLayer()
            if mark.superlayer == nil {
                markerLayers[hue] = mark
                trackLayer.addSublayer(mark)
            }
            mark.frame = trackLayer.bounds
            mark.path = path
        }
        applyMarkerColors()
    }

    private func applyMarkerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (hue, mark) in markerLayers {
                mark.fillColor = NSColor(hue.solid).withAlphaComponent(hue == .primary ? 0.40 : 0.52).cgColor
            }
        }
    }

    private func updateLayers() {
        let h = min(15, bounds.height)
        let track = CGRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: max(bounds.width, 1), height: h)
        let documentWidth = max(trackedScrollView?.documentView?.bounds.width ?? 1, 1)
        let mediaWidth = max((trackedScrollView?.documentView as? NativeTimelineDocument)?.mediaWidth ?? contentWidth ?? documentWidth, 1)
        let visible = trackedScrollView?.timelineOverviewRect ?? CGRect(x: 0, y: 0, width: mediaWidth, height: h)
        let map = TimelineOverviewGeometry(track: track, visible: visible, mediaWidth: mediaWidth)
        let thumb = map.thumb
        let full = map.fraction > 0.9999
        let moved = geometry?.thumb != thumb
        geometry = map
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = track
        updateMarkers()
        viewportLayer.frame = thumb
        viewportLayer.borderWidth = 1
        dimmers[0].frame = CGRect(x: 0, y: track.minY, width: max(0, thumb.minX), height: h)
        dimmers[1].frame = CGRect(x: thumb.maxX, y: track.minY, width: max(0, track.maxX - thumb.maxX), height: h)
        for (index, grip) in grips.enumerated() {
            grip.frame = CGRect(x: index == 0 ? thumb.minX : thumb.maxX - 8,
                                y: thumb.minY, width: 8, height: thumb.height)
            grip.opacity = full && !isPointerInside ? 0 : 1
            grip.sublayers?.first?.frame = CGRect(x: 3.25, y: (h - 7) / 2, width: 1.5, height: 7)
        }
        CATransaction.commit()
        if moved && isPointerInside && !isPointerDown { window?.invalidateCursorRects(for: self) }
        updatePlayhead()
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        updateInteractionAppearance(animated: true)
        window?.invalidateCursorRects(for: self)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        updateInteractionAppearance(animated: true)
        window?.invalidateCursorRects(for: self)
    }

    private func updatePlayhead(time: TimeInterval? = nil, isPlaying: Bool = false) {
        let track = trackLayer.frame
        let time = time ?? playbackController?.outputTime ?? 0
        // At fit zoom both rulers use the same scale. Paint through the
        // top padding on every clock tick so the line meets the main head.
        let joined = (trackedScrollView?.timelineOverviewRect.width ?? contentWidth ?? track.width)
            >= ((trackedScrollView?.documentView as? NativeTimelineDocument)?.mediaWidth ?? contentWidth ?? track.width) - 0.5
        if isPlaying, !joined,
           let lastDisplayedOutputTime,
           abs(time - lastDisplayedOutputTime) < (1.0 / 30.0 - 0.000_1) {
            return
        }
        lastDisplayedOutputTime = time
        let fraction = min(max(time / max(duration, 0.001), 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bottom = max(track.minY - 2, 0)
        playheadLayer.frame = CGRect(
            x: track.minX + track.width * CGFloat(fraction) - 0.75,
            y: bottom, width: 1.5, height: joined ? bounds.height - bottom : track.height + 4
        )
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        endDrag()
        guard let geometry, duration > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let part = geometry.part(at: x)
        if event.clickCount == 2 && resize != nil {
            resize?(0...1, true)
            return
        }
        if event.modifierFlags.contains(.option) || resize == nil {
            drag = .seek
        } else if part == .leading || part == .trailing {
            drag = .resize(geometry, part, x)
        } else if geometry.fraction >= 0.9999 {
            drag = .seek
        } else {
            if part == .outside {
                pan(to: x / geometry.trackWidth - geometry.fraction / 2)
            }
            drag = .pan(self.geometry ?? geometry, x)
        }
        if case .seek = drag {
            playbackController?.beginScrubbing()
            updateScrubbing(with: event)
        }
        updateInteractionAppearance(animated: true)
        window?.invalidateCursorRects(for: self)
    }

    private func pan(to start: CGFloat) {
        guard let scroll = trackedScrollView else { return }
        let media = max((scroll.documentView as? NativeTimelineDocument)?.mediaWidth ?? contentWidth ?? scroll.documentView?.bounds.width ?? 1, 1)
        let viewport = scroll.timelineOverviewRect
        let x = min(max(0, start * media), max(0, media - viewport.width))
        scroll.contentView.scroll(to: .init(x: x, y: viewport.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        updateLayers()
    }

    private func updateDrag(with event: NSEvent, final: Bool) {
        let x = convert(event.locationInWindow, from: nil).x
        switch drag {
        case .seek: updateScrubbing(with: event)
        case let .pan(map, press): pan(to: map.pan(by: x - press))
        case let .resize(map, part, press): resize?(map.resize(part, by: x - press), final)
        case nil: break
        }
    }

    override func mouseDragged(with event: NSEvent) { updateDrag(with: event, final: false) }

    override func mouseUp(with event: NSEvent) {
        updateDrag(with: event, final: true)
        endDrag()
    }

    private func endDrag() {
        guard let active = drag else { return }
        drag = nil
        if case .seek = active { playbackController?.endScrubbing() }
        updateInteractionAppearance(animated: true)
        window?.invalidateCursorRects(for: self)
    }

    private func updateInteractionAppearance(animated: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated && !RecorderMotion.reduces ? 0.16 : 0)
        applyMarkerColors()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let chrome = NSColor.labelColor
            playheadLayer.backgroundColor = EditorPlayheadColor.line.cgColor
            for grip in grips {
                grip.opacity = !isPointerInside && (geometry?.fraction ?? 1) > 0.9999 ? 0 : 1
            }
            grips.forEach { $0.backgroundColor = chrome.withAlphaComponent(isPointerInside ? 0.38 : 0.24).cgColor }
            dimmers.forEach { $0.backgroundColor = chrome.withAlphaComponent(0.075).cgColor }
            trackLayer.backgroundColor = chrome.withAlphaComponent(
                isPointerInside ? 0.065 : 0.035
            ).cgColor
            trackLayer.borderColor = chrome.withAlphaComponent(0.06).cgColor
            viewportLayer.backgroundColor = chrome.withAlphaComponent(
                isPointerDown ? 0.05 : isPointerInside ? 0.025 : 0
            ).cgColor
            viewportLayer.borderColor = chrome.withAlphaComponent(
                isPointerDown ? 0.52 : isPointerInside ? 0.42 : 0.35
            ).cgColor
        }
        CATransaction.commit()
    }

    private func updateScrubbing(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let track = trackLayer.frame
        guard track.width > 0 else { return }
        let fraction = min(max((local.x - track.minX) / track.width, 0), 1)
        playbackController?.updateScrubbing(to: duration * TimeInterval(fraction))

        if let geometry { pan(to: fraction - geometry.fraction / 2) }
    }

    override func resetCursorRects() {
        guard let map = geometry else { return }
        if case .resize = drag { addCursorRect(bounds, cursor: .resizeLeftRight); return }
        if case .pan = drag { addCursorRect(bounds, cursor: .closedHand); return }
        addCursorRect(bounds, cursor: map.fraction >= 0.9999 ? .pointingHand : .openHand)
        guard resize != nil else { return }
        for x in [map.thumb.minX, map.thumb.maxX - 8] {
            addCursorRect(CGRect(x: x, y: 0, width: 8, height: bounds.height), cursor: .resizeLeftRight)
        }
    }
}

extension NativeTimelineOverviewNSView: EditorPlaybackTimelineObserver {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        updatePlayhead(time: snapshot.outputTime, isPlaying: snapshot.isPlaying)
    }
}

/// Logical edges and the on-screen grips are separate. At 4096× the
/// viewport can be smaller than one pixel; it must still be possible to
/// drag the centre or an edge all the way to either endpoint.
struct TimelineOverviewGeometry: Equatable {
    enum Part: Equatable { case leading, trailing, body, outside }
    let trackWidth: CGFloat
    let fraction: CGFloat
    let start: CGFloat
    let thumb: CGRect

    init(track: CGRect, visible: CGRect, mediaWidth: CGFloat) {
        let media = max(mediaWidth, 1)
        let length = min(max(visible.width / media, 1 / EditorTimelineZoomPolicy.maximum), 1)
        let lower = min(max(visible.minX / media, 0), 1 - length)
        let size = min(track.width, max(track.width * length, 26))
        let left = length < 1 ? (track.width - size) * lower / (1 - length) : 0
        trackWidth = track.width
        fraction = length
        start = lower
        thumb = CGRect(x: track.minX + left, y: track.minY, width: size, height: track.height)
    }

    func part(at x: CGFloat) -> Part {
        guard x >= thumb.minX - 1, x <= thumb.maxX + 1 else { return .outside }
        if x <= thumb.minX + 8 { return .leading }
        if x >= thumb.maxX - 8 { return .trailing }
        return .body
    }

    func pan(by delta: CGFloat) -> CGFloat {
        let travel = max(0, 1 - fraction)
        return min(max(start + delta * travel / max(trackWidth - thumb.width, 1), 0), travel)
    }

    func resize(_ part: Part, by delta: CGFloat) -> ClosedRange<CGFloat> {
        let minimum = CGFloat(1 / EditorTimelineZoomPolicy.maximum)
        let end = start + fraction
        let change = delta / max(trackWidth, 1)
        switch part {
        case .leading: return max(0, min(end - minimum, start + change))...end
        case .trailing: return start...min(1, max(start + minimum, end + change))
        default: return start...end
        }
    }
}

struct EditorOverviewMarker: Equatable {
    let start: Double
    let end: Double
    let hue: EditorTimelineHue

    func rect(in bounds: CGRect) -> CGRect {
        let x = min(max(start, 0), 1) * bounds.width
        let length = min(max(end, 0), 1) * bounds.width - x
        let y: Double
        switch hue {
        case .subtitle: y = 1
        case .overlay, .picture, .animation, .title: y = 3
        case .primary: y = 5
        case .zoom, .motion3D, .cameraMotion, .screenEffect, .region: y = 10
        case .audio, .soundEffect: y = 12
        }
        let height: CGFloat = hue == .primary ? 4 : 1.5
        return CGRect(x: x, y: bounds.height * y / 15,
                      width: max(1, length - (hue == .primary ? 1.75 : 0.75)),
                      height: height * bounds.height / 15)
    }
}

extension EditorTimelineView {
    var timelineOverviewReadout: some View {
        TimelineScaleReadout(control: zoomControl)
            .padding(.leading, timelineLabelsCollapsed ? 4 : EditorTimelineLabelMetrics.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
    }

    func resizeTimelineOverview(to span: ClosedRange<CGFloat>, final: Bool) {
        let factor = 1 / max(span.upperBound - span.lowerBound, 1 / EditorTimelineZoomPolicy.maximum)
        timelineZoomInputCoalescer.enqueue(targetZoom: factor, pointerViewportX: nil) { zoom, _ in
            zoomTimeline(to: zoom, pointerViewportX: nil, leadingFraction: span.lowerBound)
        }
        if final { timelineZoomInputCoalescer.flush() }
    }
}

struct TimelineScaleReadout: NSViewRepresentable {
    let control: TimelineScaleControl
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> Label { Label() }
    func updateNSView(_ view: Label, context: Context) {
        control.readout = view
        view.setup(scheme)
        view.show(control.level)
    }

    final class Label: NSView {
        private let text = CATextLayer.timelineReadout()
        init() {
            super.init(frame: .zero)
            wantsLayer = true
            text.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            text.fontSize = 11
            text.alignmentMode = .left
            layer?.addSublayer(text)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            text.frame = CGRect(x: 0, y: floor(bounds.midY) - 7, width: bounds.width, height: 14)
            text.contentsScale = window?.backingScaleFactor ?? 2
            CATransaction.commit()
        }

        func setup(_ scheme: ColorScheme) {
            NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                text.foregroundColor = NSColor(EditorTheme.tertiaryText).cgColor
            }
        }

        func show(_ zoom: Double) {
            let value = zoom < 1.005 ? appLocalized("全览") :
                EditorSliderValueFormat.compact(zoom, unit: "×", digits: zoom < 10 ? 2 : 1)
            guard (text.string as? String) != value else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            text.string = value
            CATransaction.commit()
        }
    }
}
