import AppKit
import QuartzCore
import SwiftUI

// MARK: - Native timeline playback indicators

/// A tiny AppKit label fed by the canvas's one transport sample. Updating one
/// string does not invalidate the inspector, wallpaper grid or timeline lanes.
struct NativePlaybackTimeView: NSViewRepresentable {
    let playbackController: EditorPlaybackController
    let duration: TimeInterval
    var start: TimeInterval = 0

    func makeNSView(context: Context) -> NativePlaybackTimeNSView {
        let view = NativePlaybackTimeNSView()
        view.configure(playbackController, duration: duration, start: start)
        return view
    }

    func updateNSView(_ view: NativePlaybackTimeNSView, context: Context) {
        view.configure(playbackController, duration: duration, start: start)
    }

    static func dismantleNSView(_ view: NativePlaybackTimeNSView, coordinator: Void) {
        view.invalidate()
    }
}

@MainActor
final class NativePlaybackTimeNSView: NSView {
    private weak var playbackController: EditorPlaybackController?
    // Redrawing a CATextLayer on every scrub tick can block on its backing
    // store while the window server is busy. Only replace changed glyphs.
    private let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .medium)
    private lazy var advance = ("0" as NSString).size(withAttributes: [.font: font]).width
    private var glyphs: [Character: CGImage] = [:]
    private var cells: [CALayer] = []
    private var lineHeight: CGFloat { ceil(font.ascender - font.descender + font.leading) }
    private var pixelScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private var duration: TimeInterval = 0
    private var start: TimeInterval = 0
    private var lastDisplayedCentiseconds: Int?
    private var currentText = "00:00.00"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(currentText)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: lineHeight)
    }

    override func layout() {
        super.layout()
        displayTime(layout: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glyphs.removeAll()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        glyphs.removeAll()
        needsLayout = true
    }

    private func makeGlyphs(scale: CGFloat) {
        let width = Int(ceil(advance * scale)), height = Int(ceil(lineHeight * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        let template = CATextLayer()
        template.frame = CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: lineHeight)
        template.contentsScale = scale
        template.font = font
        template.fontSize = font.pointSize
        template.alignmentMode = .center
        effectiveAppearance.performAsCurrentDrawingAppearance {
            template.foregroundColor = NSColor.labelColor.cgColor
        }
        for character in "0123456789:." {
            template.string = String(character)
            context.clear(template.bounds)
            template.render(in: context)
            glyphs[character] = context.makeImage()
        }
    }

    private func displayTime(layout: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let count = currentText.utf8.count
        if layout || cells.count != count || glyphs.isEmpty {
            let scale = pixelScale
            if glyphs.isEmpty { makeGlyphs(scale: scale) }
            while cells.count > count { cells.removeLast().removeFromSuperlayer() }
            while cells.count < count {
                let cell = CALayer()
                layer?.addSublayer(cell)
                cells.append(cell)
            }
            for (i, cell) in cells.enumerated() {
                cell.contentsScale = scale
                let right = bounds.width - CGFloat(count - i - 1) * advance
                cell.frame = CGRect(x: ((right * scale).rounded() - ceil(advance * scale)) / scale,
                                    y: floor((bounds.height - lineHeight) / 2),
                                    width: ceil(advance * scale) / scale, height: lineHeight)
            }
        }
        for (i, character) in currentText.enumerated() {
            let image = glyphs[character]
            if (cells[i].contents as AnyObject?) !== image { cells[i].contents = image }
        }
    }

    func configure(_ playbackController: EditorPlaybackController, duration: TimeInterval, start: TimeInterval = 0) {
        guard self.playbackController !== playbackController || self.duration != duration || self.start != start else { return }
        self.start = start
        self.duration = duration
        if self.playbackController !== playbackController {
            self.playbackController?.removeNativeTimelineObserver(self)
            self.playbackController = playbackController
            playbackController.addNativeTimelineObserver(self)
        } else {
            updateText(playbackController.outputTime)
        }
    }

    func invalidate() {
        playbackController?.removeNativeTimelineObserver(self)
        playbackController = nil
    }

    private func updateText(_ time: TimeInterval) {
        // Use the same clamped, floor-to-centisecond representation as the
        // ruler and duration label. `String(format: "%.2f")` rounded the
        // exact final media time up while the duration label rounded down, so
        // the current time could visually read 13.58 / 13.57 at the endpoint
        // even though both clocks were already clamped to the same instant.
        let total = EditorPlaybackClockPolicy.clampedTime(time - start, duration: duration)
        let centiseconds = max(Int((total * 100).rounded(.down)), 0)
        // Consume every distinct time from the existing display-link sample.
        // A five-centisecond gate made the label step at an uneven ~20 Hz even
        // while the playhead was moving at the display cadence.
        guard centiseconds != lastDisplayedCentiseconds else { return }
        lastDisplayedCentiseconds = centiseconds
        let minutes = centiseconds / 6_000
        let seconds = (centiseconds / 100) % 60
        let fraction = centiseconds % 100
        currentText = String(format: "%02d:%02d.%02d", minutes, seconds, fraction)
        displayTime()
    }

    override func accessibilityValue() -> Any? { currentText }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension NativePlaybackTimeNSView: EditorPlaybackTimelineObserver {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        updateText(snapshot.outputTime)
    }
}

enum TimelinePlayheadGeometry {
    static let knobSize = CGSize(width: 14, height: 19)
    static let knobCenterY: CGFloat = 14.5

    static func knobHitArea(centerX: CGFloat) -> CGRect {
        CGRect(x: centerX - knobSize.width / 2, y: knobCenterY - knobSize.height / 2,
               width: knobSize.width, height: knobSize.height)
            .insetBy(dx: -4, dy: -3)
    }
}

/// A single viewport overlay lets the knob straddle the zero tick without
/// clipping and keeps both parts on the same clock through edits and scrolls.
struct NativeTimelinePlayheadView: NSViewRepresentable {
    let playbackController: EditorPlaybackController
    let duration: TimeInterval
    let scrollView: NSScrollView?
    let leadingInset: CGFloat
    let documentWidth: CGFloat
    /// While the playhead is being dragged its knob grows, so the hand can
    /// feel what it is holding.
    var isEmphasized = false

    func makeNSView(context: Context) -> NativeTimelinePlayheadNSView {
        let view = NativeTimelinePlayheadNSView()
        configure(view)
        return view
    }

    func updateNSView(_ view: NativeTimelinePlayheadNSView, context: Context) {
        configure(view)
    }

    private func configure(_ view: NativeTimelinePlayheadNSView) {
        view.configure(
            playbackController, duration: duration,
            scrollView: scrollView, leadingInset: leadingInset,
            documentWidth: documentWidth
        )
        view.setEmphasized(isEmphasized)
    }

    static func dismantleNSView(_ view: NativeTimelinePlayheadNSView, coordinator: Void) {
        view.invalidate()
    }
}

@MainActor
final class NativeTimelinePlayheadNSView: NSView {
    private weak var playbackController: EditorPlaybackController?
    private var duration: TimeInterval = 0
    private let lineRimLayer = CALayer()
    private let lineLayer = CALayer()
    private let knobLayer = CAShapeLayer()
    private let knobDot = CALayer()
    private weak var trackedScrollView: NSScrollView?
    private var scrollObservations: [NSObjectProtocol] = []
    private var leadingInset: CGFloat = 0
    private var documentWidth: CGFloat = 0
    private var isEmphasized = false

    func setEmphasized(_ emphasized: Bool) {
        guard emphasized != isEmphasized else { return }
        isEmphasized = emphasized
        CATransaction.begin()
        CATransaction.setAnimationDuration(RecorderMotion.reduces ? 0 : 0.18)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.15))
        knobLayer.setAffineTransform(emphasized ? CGAffineTransform(scaleX: 1.25, y: 1.25) : .identity)
        CATransaction.commit()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // The point lands on the exact time. Keep the grip and its inset
        // dot on the same native layer during a drag.
        knobLayer.lineWidth = 0.75
        let knobBounds = CGRect(origin: .zero, size: TimelinePlayheadGeometry.knobSize)
        let grip = CGMutablePath()
        grip.move(to: CGPoint(x: 6.1, y: 0.5))
        grip.addQuadCurve(to: CGPoint(x: 7.9, y: 0.5), control: CGPoint(x: 7, y: -0.45))
        grip.addLine(to: CGPoint(x: 13, y: 5.25))
        grip.addQuadCurve(to: CGPoint(x: 14, y: 8), control: CGPoint(x: 14, y: 6.2))
        grip.addLine(to: CGPoint(x: 14, y: 15))
        grip.addQuadCurve(to: CGPoint(x: 10, y: 19), control: CGPoint(x: 14, y: 19))
        grip.addLine(to: CGPoint(x: 4, y: 19))
        grip.addQuadCurve(to: CGPoint(x: 0, y: 15), control: CGPoint(x: 0, y: 19))
        grip.addLine(to: CGPoint(x: 0, y: 8))
        grip.addQuadCurve(to: CGPoint(x: 1, y: 5.25), control: CGPoint(x: 0, y: 6.2))
        grip.closeSubpath()
        knobLayer.path = grip
        knobDot.frame = CGRect(x: 4.5, y: 9.5, width: 5, height: 5)
        knobDot.cornerRadius = 2.5
        knobLayer.addSublayer(knobDot)
        // Keep the path and bounds in the same coordinate space. Updating
        // frame while a scale transform is active changes bounds underneath
        // the fixed path, leaving the grip off-centre after a seek.
        knobLayer.bounds = knobBounds
        // A solid, narrow rim separates the line from media without a
        // moving blur/shadow surface crossing the clip's selection glow.
        layer?.addSublayer(lineRimLayer)
        layer?.addSublayer(lineLayer)
        layer?.addSublayer(knobLayer)
        updateAppearanceColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            lineLayer.backgroundColor = EditorPlayheadColor.line.cgColor
            lineRimLayer.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.6).cgColor
            knobLayer.fillColor = EditorPlayheadColor.line.cgColor
            knobDot.backgroundColor = SkyInk.inverse.cgColor
            knobLayer.strokeColor = NSColor.windowBackgroundColor.cgColor
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    func configure(
        _ playbackController: EditorPlaybackController,
        duration: TimeInterval,
        scrollView: NSScrollView?,
        leadingInset: CGFloat,
        documentWidth: CGFloat
    ) {
        let clampedDuration = max(duration, 0)
        let unchanged = self.playbackController === playbackController
            && self.duration == clampedDuration
            && self.trackedScrollView === scrollView
            && self.leadingInset == leadingInset
            && self.documentWidth == documentWidth
        guard !unchanged else { return }
        if self.playbackController !== playbackController {
            self.playbackController?.removeNativeTimelineObserver(self)
            playbackController.addNativeTimelineObserver(self)
        }
        self.playbackController = playbackController
        self.duration = clampedDuration
        self.leadingInset = leadingInset
        self.documentWidth = documentWidth
        if trackedScrollView !== scrollView {
            scrollObservations.forEach(NotificationCenter.default.removeObserver)
            scrollObservations.removeAll(keepingCapacity: true)
            trackedScrollView = scrollView
            if let clipView = scrollView?.contentView {
                clipView.postsBoundsChangedNotifications = true
                scrollObservations.append(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: clipView,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateLayers() }
                })
            }
            if let documentView = scrollView?.documentView {
                documentView.postsFrameChangedNotifications = true
                for name in [NSView.frameDidChangeNotification, NativeTimelineDocument.projectionChanged] {
                    scrollObservations.append(NotificationCenter.default.addObserver(
                        forName: name,
                        object: documentView,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.updateLayers() }
                    })
                }
            }
        }
        updateLayers()
    }

    func invalidate() {
        playbackController?.removeNativeTimelineObserver(self)
        playbackController = nil
        scrollObservations.forEach(NotificationCenter.default.removeObserver)
        scrollObservations.removeAll(keepingCapacity: false)
        trackedScrollView = nil
    }

    private func updateLayers(time: TimeInterval? = nil) {
        let time = time ?? playbackController?.outputTime ?? 0
        let fraction = min(max(time / max(duration, 0.001), 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let visible = trackedScrollView?.timelineVisibleMediaRect
        let width = (trackedScrollView?.documentView as? NativeTimelineDocument)?.mediaWidth ?? documentWidth
        let offset = width * CGFloat(fraction) - (visible?.minX ?? 0)
        let x = leadingInset + offset
        let viewportWidth = visible?.width ?? max(bounds.width - leadingInset, 0)
        let hidden = offset < 0 || offset > viewportWidth
        lineRimLayer.isHidden = hidden
        lineLayer.isHidden = hidden
        knobLayer.isHidden = hidden
        let length = max(0, bounds.height - TimelinePlayheadGeometry.knobCenterY)
        lineLayer.frame = CGRect(x: x - 0.75, y: 0, width: 1.5, height: length)
        lineRimLayer.frame = CGRect(x: x - 1.75, y: 0, width: 3.5, height: length)
        knobLayer.position = CGPoint(x: x, y: length)
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension NativeTimelinePlayheadNSView: EditorPlaybackTimelineObserver {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        // The transport can still be serving the previous composition.
        // Only the ruler's layout pass owns the displayed duration.
        updateLayers(time: snapshot.outputTime)
    }
}

/// The monitor's one thin progress line (编辑器第二版 · 监视器): 3 pt, the
/// played part in the accent; press or drag anywhere on it to seek. The hit
/// area is taller than the line so it is easy to grab.
struct NativeMonitorProgressView: NSViewRepresentable {
    let playbackController: EditorPlaybackController
    let duration: TimeInterval
    var clipStart: TimeInterval? = nil

    func makeNSView(context: Context) -> NativeMonitorProgressNSView {
        let view = NativeMonitorProgressNSView()
        view.configure(playbackController: playbackController, duration: duration, clipStart: clipStart)
        return view
    }

    func updateNSView(_ view: NativeMonitorProgressNSView, context: Context) {
        view.configure(playbackController: playbackController, duration: duration, clipStart: clipStart)
    }

    static func dismantleNSView(_ view: NativeMonitorProgressNSView, coordinator: Void) {
        view.invalidate()
    }
}

@MainActor
final class NativeMonitorProgressNSView: NSView {
    static let lineHeight: CGFloat = 3
    private weak var playbackController: EditorPlaybackController?
    private var duration: TimeInterval = 0
    private var clipStart: TimeInterval?
    private var time: TimeInterval = 0
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var isPointerDown = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for layer in [trackLayer, fillLayer] {
            layer.cornerRadius = Self.lineHeight / 2
            layer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
            self.layer?.addSublayer(layer)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(appLocalized("播放进度"))
        updateColors(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    func configure(playbackController: EditorPlaybackController, duration: TimeInterval, clipStart: TimeInterval? = nil) {
        if self.playbackController !== playbackController {
            self.playbackController?.removeNativeTimelineObserver(self)
            playbackController.addNativeTimelineObserver(self)
        }
        self.playbackController = playbackController
        self.duration = max(duration, 0)
        self.clipStart = clipStart
        time = playbackController.outputTime - (clipStart ?? 0)
        updateLayers()
    }

    func invalidate() {
        playbackController?.removeNativeTimelineObserver(self)
        playbackController = nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    private var trackRect: CGRect {
        CGRect(x: 0, y: floor((bounds.height - Self.lineHeight) / 2), width: max(bounds.width, 1), height: Self.lineHeight)
    }

    private func updateLayers() {
        let track = trackRect
        let fraction = duration > 0 ? min(max(time / duration, 0), 1) : 0
        let fillWidth = track.width * CGFloat(fraction)
        if trackLayer.frame == track, abs(fillLayer.frame.width - fillWidth) < 0.25 {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = track
        fillLayer.frame = CGRect(x: track.minX, y: track.minY, width: fillWidth, height: track.height)
        CATransaction.commit()
    }

    override func accessibilityValue() -> Any? {
        EditorView.transportTimestamp(time)
    }

    private func updateColors(animated: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.12 : 0)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(
                isPointerDown || isPointerInside ? 0.12 : 0.08
            ).cgColor
            fillLayer.backgroundColor = EditorPlayheadColor.line.cgColor
        }
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        updateColors(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        updateColors(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPointerDown = true
        updateColors(animated: true)
        playbackController?.beginScrubbing()
        scrub(with: event)
    }

    override func mouseDragged(with event: NSEvent) { scrub(with: event) }

    override func mouseUp(with event: NSEvent) {
        scrub(with: event)
        playbackController?.endScrubbing()
        isPointerDown = false
        updateColors(animated: true)
    }

    private func scrub(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let track = trackRect
        guard track.width > 0, duration > 0 else { return }
        let fraction = min(max((local.x - track.minX) / track.width, 0), 1)
        let target = duration * TimeInterval(fraction)
        time = target
        // The segment end belongs to the next cut. Keep even the last
        // pixel of a crop scrub on the source whose handles are visible.
        let position = Self.scrubTime(target, duration: duration, clipStart: clipStart)
        playbackController?.updateScrubbing(to: position)
        updateLayers()
    }

    static func scrubTime(_ position: TimeInterval, duration: TimeInterval, clipStart: TimeInterval?) -> TimeInterval {
        guard let clipStart else { return position }
        return clipStart + min(max(position, 0), max(0, duration - min(1 / 600.0, duration / 2)))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }
}

extension NativeMonitorProgressNSView: EditorPlaybackTimelineObserver {
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        time = snapshot.outputTime - (clipStart ?? 0)
        updateLayers()
    }
}

enum EditorPlayheadColor {
    static let line = SkyInk.focus
}
