import AppKit
import QuartzCore
import RecorderCore
import SwiftUI

extension CATextLayer {
    /// The backing image can update after the transaction that set the
    /// string. A default contents fade superimposes successive timecodes.
    /// Keep the glyphs current even when their container is in motion.
    static func timelineReadout() -> CATextLayer {
        let layer = CATextLayer()
        layer.actions = ["contents": NSNull()]
        return layer
    }
}

/// Pointer coordinates and draft values belong to a single press. Publishing
/// these at mouse frequency would invalidate the document, filmstrip and audio
/// cache even when only the trim handle moved by a pixel.
@MainActor
final class TimelineInteractionMotion {
    var primaryPointerSession: PrimarySegmentPointerSession?
    var pickup: PrimarySegmentReorderDraft?
    var overlayPointerPress: EditorOverlayPointerPress?
    var overlayOriginY: CGFloat?
    var interactionID: UUID?
    var trim: PrimarySegmentTrimDraft?
    var retime: PrimarySegmentRetimeDraft?
    var overlayTiming: OverlayTiming?
    var overlayClip: TimelineOverlayClip?
    var effectFrame: CGRect?
    weak var surface: TimelineInteractionView?
    var reordering: TimelineReorderProjection?
    private var remap: Task<Void, Never>?
    private var projection: (base: ProjectTimeline, durations: [UUID: TimeInterval], ids: Set<UUID>,
                             slot: Int, result: ProjectTimeline)?

    func previewReorder(_ draft: PrimarySegmentReorderDraft, timeline: ProjectTimeline,
                        durations: [UUID: TimeInterval], accept: @escaping (ProjectTimeline) -> Void) {
        cancelWorker()
        let ids = draft.segmentIDs, slot = draft.destination
        remap = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as ProjectTimeline? }
                return try? ProjectTimelineEditing.movePrimarySegments(
                    in: timeline, segmentIDs: ids, toIndex: slot, sourceDurations: durations)
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let result else { return }
            self?.projection = (timeline, durations, ids, slot, result)
            accept(result)
        }
    }

    // Reuse a completed draft only for the exact edit just shown. A fast
    // release may reach a new slot before the worker has even started.
    func resolveReorder(_ draft: PrimarySegmentReorderDraft, timeline: ProjectTimeline,
                        durations: [UUID: TimeInterval]) throws -> ProjectTimeline {
        if let projection, projection.slot == draft.destination, projection.ids == draft.segmentIDs,
           projection.durations == durations, projection.base == timeline {
            return projection.result
        }
        return try ProjectTimelineEditing.movePrimarySegments(in: timeline, segmentIDs: draft.segmentIDs,
            toIndex: draft.destination, sourceDurations: durations)
    }

    func cancelRemap() {
        reordering?.end()
        reordering = nil
        cancelWorker()
    }

    private func cancelWorker() {
        projection = nil
        remap?.cancel()
        remap = nil
    }

    func reset() {
        cancelRemap()
        trim = nil
        retime = nil
        overlayTiming = nil
        overlayClip = nil
        effectFrame = nil
        surface?.cancel()
    }
}

struct TimelineInteractionSurface: NSViewRepresentable {
    let motion: TimelineInteractionMotion
    let scroll: NSScrollView?
    let rulerHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> TimelineInteractionView {
        TimelineInteractionView(frame: .zero)
    }

    func updateNSView(_ view: TimelineInteractionView, context: Context) {
        motion.surface = view
        view.scroll = scroll
        view.rulerHeight = rulerHeight
        view.reduceMotion = reduceMotion
    }

    static func dismantleNSView(_ view: TimelineInteractionView, coordinator: Void) {
        view.cancel()
    }
}

/// A viewport-sized, non-interactive surface in the same coordinate system
/// as the playhead. It never owns the edit or intercepts a mouse-up.
@MainActor
final class TimelineInteractionView: NSView {
    weak var scroll: NSScrollView?
    var reduceMotion = false
    var rulerHeight: CGFloat = 0
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { nil }

    private var active: Feedback?
    private var retiring: CALayer?
    private var removal: Task<Void, Never>?
    private var visibleX: CGFloat { scroll?.timelineVisibleMediaRect.minX ?? -TimelineAxis.inset }

    private final class Feedback {
        let id: UUID
        let root = CALayer()
        let band = CALayer()
        let dim = CALayer()
        let body = CALayer()
        let picture = CALayer()
        let rim = CALayer()
        let grip = CALayer()
        let handle = CALayer()
        let notch = CALayer()
        let chip = CATextLayer.timelineReadout()
        var subtitle: CATextLayer?
        var cropOffset: CGFloat = 0
        var destination: CGPoint?

        init(id: UUID) {
            self.id = id
            root.addSublayer(band)
            root.addSublayer(dim)
            root.addSublayer(body)
            body.addSublayer(picture)
            body.addSublayer(rim)
            root.addSublayer(grip)
            root.addSublayer(handle)
            handle.addSublayer(notch)
            root.addSublayer(chip)
        }
    }

    private func color(_ color: Color, _ alpha: CGFloat = 1) -> CGColor {
        var resolved = NSColor.clear.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).withAlphaComponent(alpha).cgColor
        }
        return resolved
    }

    private func immediate(_ work: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        work()
        CATransaction.commit()
    }

    private func feedback(id: UUID) -> Feedback {
        if let active, active.id == id { return active }
        cancel()
        let item = Feedback(id: id)
        item.root.frame = bounds
        let accent = color(EditorTheme.accent)
        let inverse = color(EditorTheme.onAccentFill)
        item.band.backgroundColor = color(EditorTheme.focus)
        item.band.cornerRadius = 1.25
        item.rim.borderColor = accent
        item.rim.borderWidth = TimelineTrimGrip.rim
        item.rim.cornerCurve = .continuous
        item.rim.cornerRadius = EditorTimelineClipGeometry.corner
        item.grip.backgroundColor = accent
        item.grip.cornerRadius = TimelineTrimGrip.rim / 2
        item.handle.cornerRadius = TimelineTrimGrip.outsideWidth / 2
        item.handle.backgroundColor = accent
        item.handle.borderColor = inverse
        item.handle.borderWidth = TimelineTrimGrip.border
        item.notch.cornerRadius = TimelineTrimGrip.lineWidth / 2
        item.notch.backgroundColor = inverse
        item.chip.backgroundColor = NSColor(white: 0.15, alpha: 1).cgColor
        item.chip.foregroundColor = NSColor.white.cgColor
        item.chip.alignmentMode = .center
        item.chip.cornerRadius = 7
        item.chip.contentsScale = window?.backingScaleFactor ?? 2
        layer?.addSublayer(item.root)
        active = item
        return item
    }

    private func highlight(_ item: Feedback, from x: CGFloat, to end: CGFloat) {
        let left = max(0, x - visibleX)
        let right = min(bounds.width, end - visibleX)
        item.band.frame = CGRect(x: left, y: rulerHeight - 2.5, width: max(0, right - left), height: 2.5)
    }

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    private func label(_ item: Feedback, text: String, x: CGFloat, above top: CGFloat) {
        let chip = item.chip
        if (chip.string as? NSAttributedString)?.string != text {
            let string = NSAttributedString(string: text, attributes: [
                .font: Self.font, .foregroundColor: NSColor.white, .baselineOffset: -4
            ])
            chip.string = string
            chip.bounds.size = CGSize(width: min(ceil(string.size().width) + 18, max(1, bounds.width - 8)), height: 23)
        }
        let half = chip.bounds.width / 2
        chip.position = CGPoint(x: min(max(half + 4, x), bounds.width - half - 4), y: max(14, top - 18))
    }

    // Only capture the visible part of the picked-up clip, once. In particular
    // a 4096× timeline must never allocate a document-sized backing store.
    private func snapshot(_ rect: CGRect) -> (CGImage, CGRect)? {
        guard let scroll, let document = scroll.documentView as? NativeTimelineDocument else { return nil }
        let area = rect.offsetBy(dx: document.mediaInset, dy: 0).intersection(scroll.documentVisibleRect)
            .intersection(document.bounds)
        guard !area.isEmpty else { return nil }
        let host = document.host
        let areaInHost = host.convert(area, from: document)
        let scale = window?.backingScaleFactor ?? 2
        guard let content = host.layer, let context = CGContext(
            data: nil, width: Int(ceil(areaInHost.width * scale)), height: Int(ceil(areaInHost.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Use the last drawn layers. Asking the hosting view to cacheDisplay
        // here would synchronously lay out the entire document a second time.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -areaInHost.minX, y: -areaInHost.minY)
        renderVisibleLayers(of: content, in: areaInHost, context: context)
        guard let image = context.makeImage() else { return nil }
        return (image, area.offsetBy(dx: -document.mediaInset, dy: 0))
    }

    // A small output bitmap alone doesn't prevent CALayer from drawing
    // unrelated tracks. Cull off-clip siblings on a flat hosting layer.
    // Keep the normal compositor for transformed or grouped content.
    private func renderVisibleLayers(of host: CALayer, in area: CGRect, context: CGContext) {
        guard host.contents == nil, host.backgroundColor == nil, host.mask == nil,
              !host.isGeometryFlipped, CATransform3DIsIdentity(host.sublayerTransform),
              let layers = host.sublayers, !layers.isEmpty else {
            host.render(in: context)
            return
        }
        let visible = layers.filter { !$0.isHidden && $0.opacity > 0 && ($0.frame.intersects(area) || $0.bounds.isEmpty) }
        guard visible.allSatisfy({ CATransform3DIsIdentity($0.transform) && $0.zPosition == 0 }) else {
            host.render(in: context)
            return
        }
        for layer in visible {
            let origin = layer.convert(.zero, to: host) as CGPoint
            context.saveGState()
            context.translateBy(x: origin.x, y: origin.y)
            layer.render(in: context)
            context.restoreGState()
        }
    }

    /// The pickup bitmap follows the hand directly. The real row is free
    /// to rearrange into the eventual order independently, at slot crossings.
    @discardableResult
    func move(id: UUID, frame: CGRect, hue: EditorTimelineHue, offset: CGSize, target: CGPoint,
              caption: String, cursor: CGFloat, shadeOrigin: Bool = false, transferring: Bool = false) -> Bool {
        guard scroll != nil, layer != nil, !bounds.isEmpty else { return false }
        let pickup = active?.id != id
        let photo = pickup ? snapshot(frame) : nil
        if pickup && photo == nil { return false }
        immediate {
            let item = feedback(id: id)
            let card = item.body
            if let (image, crop) = photo {
                item.cropOffset = crop.minX - frame.minX
                card.bounds.size = crop.size
                let radius = min(EditorTimelineClipGeometry.corner, crop.width / 2)
                card.shadowOpacity = 0.24
                card.shadowRadius = 7
                card.shadowOffset = CGSize(width: 0, height: 3)
                card.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
                item.picture.frame = card.bounds
                item.picture.cornerRadius = radius
                item.picture.masksToBounds = true
                item.picture.contents = image
                item.rim.frame = card.bounds
                item.rim.cornerRadius = radius
            }
            if shadeOrigin {
                item.dim.frame = CGRect(x: frame.minX + item.cropOffset - visibleX, y: frame.minY,
                                        width: card.bounds.width, height: card.bounds.height)
                if item.dim.backgroundColor == nil {
                    item.dim.backgroundColor = color(EditorTheme.chromeBar, 0.79)
                    item.dim.cornerRadius = item.picture.cornerRadius
                }
            }
            item.dim.isHidden = !shadeOrigin
            card.opacity = transferring ? 0.7 : 1
            let lift: CGFloat = reduceMotion ? 0 : 5
            card.frame.origin = CGPoint(x: frame.minX + item.cropOffset + offset.width - visibleX,
                                        y: frame.minY + offset.height - lift)
            item.destination = CGPoint(x: target.x + item.cropOffset - visibleX + card.bounds.width / 2,
                                       y: target.y + card.bounds.height / 2)
            if pickup && !reduceMotion {
                animate(card, key: "transform.translation.y", from: lift, to: 0, duration: 0.12)
                animate(card, key: "opacity", from: 0.55, to: card.opacity, duration: 0.11)
            }
            if hue != .primary { highlight(item, from: target.x, to: target.x + frame.width) }
            label(item, text: caption, x: cursor - visibleX, above: card.frame.minY)
        }
        return true
    }

    // A shrinking subtitle needs one legible line anchored to its surviving
    // span. Reuse the typeset text and change only the clipping width.
    private func resizeSubtitle(_ item: Feedback, text: String, visible: CGRect, leading: Bool) {
        let title: CATextLayer
        if let current = item.subtitle {
            title = current
        } else {
            title = CATextLayer.timelineReadout()
            title.contentsScale = item.chip.contentsScale
            title.truncationMode = .end
            title.foregroundColor = color(EditorTheme.onAccentFill)
            title.font = AppTypography.mediumLabel(size: 12)
            title.fontSize = 12
            title.string = text
            item.picture.addSublayer(title)
            item.picture.backgroundColor = color(EditorTimelineHue.subtitle.clipFill(.editing))
            item.picture.cornerRadius = 6
            item.picture.masksToBounds = true
            item.subtitle = title
        }
        item.picture.frame = visible
        let space: CGFloat = visible.width >= TimelineTrimGrip.minimumInsideWidth ? 10 : 0
        let margin: CGFloat = visible.width >= 36 ? 7 : 2
        title.frame = CGRect(x: margin + (leading ? space : 0), y: (visible.height - 16) / 2,
                            width: max(0, visible.width - margin * 2 - space), height: 24)
        title.isHidden = visible.width < 16
    }

    /// Reveal the actual surviving pixels. Never rescale the old thumbnails,
    /// text or sound to simulate a different duration.
    func resize(id: UUID, frame: CGRect, hue: EditorTimelineHue, leading: Bool, edge: CGFloat,
                length: TimeInterval, delta: TimeInterval, subtitle: String? = nil) {
        immediate {
            let item = feedback(id: id)
            highlight(item, from: leading ? edge : frame.minX, to: leading ? frame.maxX : edge)
            let oldEdge = leading ? frame.minX : frame.maxX
            let shrinking = leading ? edge > oldEdge : edge < oldEdge
            let changed = CGRect(x: min(oldEdge, edge) - visibleX, y: frame.minY,
                                 width: abs(edge - oldEdge), height: frame.height)
            let clipped = changed.intersection(bounds)
            item.dim.frame = clipped.isNull ? .zero : clipped
            item.dim.backgroundColor = shrinking ? color(EditorTheme.chromeBar, 0.84) : color(hue.clipFill(.editing), 0.92)
            let start = max(0, (leading ? edge : frame.minX) - visibleX)
            let end = min(bounds.width, (leading ? frame.maxX : edge) - visibleX)
            if let subtitle {
                let area = CGRect(x: start, y: frame.minY, width: max(0, end - start), height: frame.height)
                resizeSubtitle(item, text: subtitle, visible: area, leading: leading)
            }
            let x = edge - visibleX
            let inside = end - start >= TimelineTrimGrip.minimumInsideWidth
            let w = TimelineTrimGrip.outsideWidth
            let h = inside ? TimelineTrimGrip.bodyHeight(frame.height)
                : TimelineTrimGrip.outsideHeight(frame.height, primary: hue == .primary)
            let side: CGFloat = leading ? 1 : -1
            let offset = EditorTimelineClipGeometry.halfGap + (inside ? w : -w) / 2
            let mark = TimelineTrimGrip.markHeight(h)
            let edgeWidth = TimelineTrimGrip.rim
            item.grip.frame = CGRect(x: x - edgeWidth / 2, y: frame.minY, width: edgeWidth, height: frame.height)
            item.handle.bounds.size = CGSize(width: w, height: h)
            item.handle.position = CGPoint(x: x + side * offset, y: frame.midY)
            item.notch.bounds.size = CGSize(width: TimelineTrimGrip.lineWidth, height: mark)
            item.notch.position = CGPoint(x: w / 2, y: h / 2)
            let change = abs(delta) < 0.005 ? "" : String(format: "   %+.2f s", delta)
            label(item, text: String(format: "%.2f s", length) + change, x: x, above: frame.minY)
        }
    }

    /// Common presentation for the free-positioned tracks. Constraints
    /// (snapping, subtitle collision and media limits) are resolved upstream.
    func present(id: UUID, frame: CGRect, hue: EditorTimelineHue, mode: EditorMotionTimelineEditMode,
                 start: CGFloat, end: CGFloat, scale: CGFloat, yOffset: CGFloat,
                 cursor: CGFloat, caption: String, subtitle: String? = nil) -> Bool {
        guard scroll != nil, layer != nil, !bounds.isEmpty else { return false }
        if mode == .move {
            return move(id: id, frame: frame, hue: hue,
                        offset: CGSize(width: start - frame.minX, height: yOffset),
                        target: CGPoint(x: start, y: frame.minY), caption: caption, cursor: cursor)
        }
        resize(id: id, frame: frame, hue: hue, leading: mode == .leading,
               edge: mode == .leading ? start : end, length: (end - start) / scale,
               delta: (end - start - frame.width) / scale, subtitle: subtitle)
        return true
    }

    private func animate(_ layer: CALayer, key: String, from: Any, to: Any, duration: TimeInterval) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.82, 0.26, 1)
        layer.add(animation, forKey: key)
    }

    func revealSlot() {
        immediate { active?.dim.isHidden = true }
    }

    /// On a main-track reorder, start settling the lifted pixels before
    /// the inspector and the new mix are laid out. The next click can
    /// interrupt the movement immediately.
    func land(beforeReorder: Bool = false) {
        guard let item = active, !reduceMotion, let destination = item.destination else {
            cancel()
            return
        }
        active = nil
        immediate {
            let card = item.body
            let start = card.presentation()?.position ?? card.position
            card.removeAllAnimations()
            card.position = destination
            animate(card, key: "position", from: start, to: destination, duration: 0.22)
            item.chip.isHidden = true
            item.band.isHidden = true
            item.dim.isHidden = true
            if beforeReorder {
                animate(card, key: "shadowOpacity", from: card.shadowOpacity, to: 0, duration: 0.18)
                card.shadowOpacity = 0
            }
            retire(item.root, handoff: beforeReorder)
        }
        // Otherwise the first frame of the drop waits for the entire new
        // workspace to commit. Only flush this one noninteractive layer move.
        if beforeReorder { CATransaction.flush() }
    }

    /// Capture before editing. Release only the retained section toward the
    /// join, at its original pixel scale. Interactions already hit the new cut.
    func ripple(from seam: CGFloat, by delta: CGFloat, frame: CGRect) {
        cancel()
        guard !reduceMotion, abs(delta) >= 1, abs(delta) < bounds.width,
              seam < visibleX + bounds.width,
              seam >= visibleX - bounds.width else { return }
        let rect = CGRect(x: seam, y: frame.minY,
                          width: visibleX + bounds.width - seam, height: frame.height)
        guard let (image, crop) = snapshot(rect) else { return }
        immediate {
            let root = CALayer()
            root.frame = bounds
            let tail = CALayer()
            tail.contents = image
            tail.frame = crop.offsetBy(dx: -visibleX + delta, dy: 0)
            root.addSublayer(tail)
            layer?.addSublayer(root)
            let travel = min(110, max(-110, delta))
            animate(tail, key: "transform.translation.x", from: -travel, to: 0, duration: 0.20)
            retire(root)
        }
    }

    func exit(_ frame: CGRect) {
        cancel()
        guard !reduceMotion, let (image, crop) = snapshot(frame) else { return }
        immediate {
            let card = CALayer()
            card.frame = crop.offsetBy(dx: -visibleX, dy: 0)
            card.contents = image
            card.masksToBounds = true
            card.cornerRadius = 6
            layer?.addSublayer(card)
            animate(card, key: "transform.translation.y", from: 0, to: -4, duration: 0.15)
            retire(card, exit: true)
        }
    }

    func cut(at x: CGFloat, row: ClosedRange<CGFloat>) {
        cancel()
        let local = x - visibleX
        guard local >= 0, local <= bounds.width else { return }
        immediate {
            let root = CALayer()
            root.frame = bounds
            for direction in [-1, 0, 1] {
                let line = CALayer()
                line.backgroundColor = color(EditorTheme.accent, direction == 0 ? 1 : 0.65)
                line.frame = CGRect(x: local - 1, y: row.lowerBound,
                                    width: 2, height: row.upperBound - row.lowerBound)
                line.cornerRadius = 1
                root.addSublayer(line)
                if !reduceMotion {
                    animate(line, key: "transform.translation.x", from: 0, to: direction * 9, duration: 0.20)
                }
            }
            layer?.addSublayer(root)
            retire(root)
        }
    }

    private func retire(_ root: CALayer, exit: Bool = false, handoff: Bool = false) {
        retiring = root
        if handoff {
            // Keep the lifted card opaque until both the landing and the
            // replacement row are ready, even on a slow first edit.
            let deadline = ContinuousClock.now + .milliseconds(145)
            removal = Task { [weak self, weak root] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, let root, self.retiring === root else { return }
                self.immediate {
                    root.opacity = 0
                    self.animate(root, key: "opacity", from: 1, to: 0, duration: 0.08)
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard self.retiring === root else { return }
                root.removeFromSuperlayer()
                self.retiring = nil
            }
            return
        }
        root.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 0.94, 0]
        fade.keyTimes = exit ? [0, 0.08, 1] : [0, 0.48, 1]
        fade.duration = exit ? 0.15 : 0.2
        root.add(fade, forKey: "opacity")
        removal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(230))
            guard !Task.isCancelled else { return }
            self?.retiring?.removeFromSuperlayer()
            self?.retiring = nil
        }
    }

    func cancel() {
        removal?.cancel()
        retiring?.removeFromSuperlayer()
        retiring = nil
        active?.root.removeFromSuperlayer()
        active = nil
    }
}

extension EditorTimelineView {
    /// Zoom, screen motion and camera motion share a gesture model. Use
    /// the same packed geometry as the AI indicator, once per pickup.
    func presentEffectDrag(_ value: DragGesture.Value, selection: EditorSelection, id: UUID,
                           mode: EditorMotionTimelineEditMode, original: ClosedRange<Double>,
                           result: ClosedRange<Double>, width: CGFloat, duration: TimeInterval,
                           hue: EditorTimelineHue, preview: @escaping () -> Void) {
        guard let owner = timelineInteractionID else { return }
        let scale = width / max(duration, 0.001)
        if motionGestureOrigin?.partnerOrigins.isEmpty != false,
           let surface = interactionMotion.surface, abs(value.translation.width) >= 3 || liftedEffectID == id {
            if interactionMotion.effectFrame == nil {
                let layout = agentTimelineLayout(duration: duration, width: width)
                if let row = layout.row(selection) {
                    // Only a pickup needs the full painted width. A grip on
                    // a tiny clip may sit outside its actual time range.
                    let minimum: CGFloat = mode == .move ? (hue == .zoom ? 14 : 7) : 0
                    interactionMotion.effectFrame = CGRect(x: original.lowerBound * scale, y: row.lowerBound,
                        width: max(minimum, (original.upperBound - original.lowerBound) * scale),
                        height: row.upperBound - row.lowerBound)
                }
            }
            if let frame = interactionMotion.effectFrame,
               surface.present(id: id, frame: frame, hue: hue, mode: mode, start: result.lowerBound * scale,
                            end: result.upperBound * scale, scale: scale, yOffset: 0, cursor: value.location.x,
                            caption: timelineTimestamp(result.lowerBound)), liftedEffectID != id {
                liftedEffectID = id
            }
        }
        EditorDragFrameCoalescer.shared.submit {
            guard editorStore.interaction?.id == owner, timelineInteractionID == owner else { return }
            preview()
        }
    }

    func endEffectDrag(_ value: DragGesture.Value) {
        EditorDragFrameCoalescer.shared.flush()
        if liftedEffectID != nil {
            if abs(value.translation.width) < 3 { interactionMotion.surface?.cancel() }
            else { interactionMotion.surface?.land() }
            liftedEffectID = nil
        }
        interactionMotion.effectFrame = nil
    }
}

extension EditorTimelineView {
    func showSplit(at time: TimeInterval, selection: EditorSelection) {
        let width = primaryInteractionWidth, duration = max(timelineDuration, 0.001)
        let layout = agentTimelineLayout(duration: duration, width: width)
        guard let row = layout.row(selection) else { return }
        interactionMotion.surface?.cut(at: time / duration * width, row: row)
    }

    func showRemoval(_ target: EditorTimelineDeleteTarget) {
        guard let surface = interactionMotion.surface, !surface.reduceMotion else { return }
        let width = primaryInteractionWidth, duration = max(timelineDuration, 0.001)
        let scale = width / duration
        let layout = agentTimelineLayout(duration: duration, width: width)
        func lift(_ item: EditorSelection, _ start: Double, _ end: Double) {
            guard let row = layout.row(item) else { return }
            surface.exit(CGRect(x: start * scale, y: row.lowerBound,
                                width: (end - start) * scale, height: row.upperBound - row.lowerBound))
        }
        switch target {
        case .primarySegment(let id):
            if let segment = timelineMap?.segments.first(where: { $0.id == id }) {
                lift(.primarySegment(id), segment.outputStart, segment.outputEnd)
            }
        case .zoom(let id):
            if let clip = zoomAnimation(id: id) { lift(.zoom(id), clip.startTime, clip.endTime) }
        case .screenMotion(let id):
            if let clip = persistedMotionClip(track: .screen, id: id) {
                lift(.screenMotion(id), clip.timing.startTime, clip.timing.endTime)
            }
        case .cameraMotion(let id):
            if let clip = persistedMotionClip(track: .camera, id: id) {
                lift(.cameraMotion(id), clip.timing.startTime, clip.timing.endTime)
            }
        default:
            if let clip = overlayTimelineClips.first(where: {
                EditorTimelineDeleteTarget(selection: $0.kind.selection(id: $0.id)) == target
            }) {
                lift(clip.kind.selection(id: clip.id), clip.timing.startTime, clip.timing.endTime)
            }
        }
    }
}
