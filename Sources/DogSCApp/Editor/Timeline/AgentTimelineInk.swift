import AppKit
import QuartzCore
import RecorderCore

/// A fixed number of compositor layers regardless of the length of the
/// recording. Only a different operation or viewport changes the paths.
@MainActor
final class AgentTimelineInk {
    private let root = CALayer()
    private let band = CALayer()
    private let fill = CAShapeLayer()
    private let marks = CAShapeLayer()
    private let left = CAShapeLayer()
    private let right = CAShapeLayer()
    private let sheen = CAGradientLayer()
    private let sheenMask = CAShapeLayer()
    private let reveal = CALayer()
    private let beyondDrag = CALayer()
    private let hand = AgentTimelinePointer()
    private var visible = false
    private var resumeUntil: TimeInterval = 0

    init(parent: CALayer) {
        parent.addSublayer(root)
        root.opacity = 0
        root.addSublayer(band)
        band.addSublayer(fill)
        band.addSublayer(sheen)
        sheen.mask = sheenMask
        sheen.startPoint = CGPoint(x: 0, y: 0.5)
        sheen.endPoint = CGPoint(x: 1, y: 0.5)
        sheen.opacity = 0
        reveal.backgroundColor = NSColor.black.cgColor
        reveal.anchorPoint = .zero
        beyondDrag.backgroundColor = NSColor.black.cgColor
        reveal.addSublayer(beyondDrag)
        for line in [marks, left, right] {
            line.fillColor = nil
            line.lineCap = .round
            line.lineJoin = .round
            band.addSublayer(line)
        }
        hand.install(in: root)
    }

    func hide(immediately: Bool, handoff: Bool = false) {
        if handoff && !visible { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let opacity = root.presentation()?.opacity ?? root.opacity
        if handoff {
            // Retain only the on-screen position, never the old time marks.
            hand.freezePosition()
            band.isHidden = true
            resumeUntil = CACurrentMediaTime() + 0.20
        } else {
            resumeUntil = 0
        }
        root.removeAllAnimations()
        root.opacity = 0
        visible = false
        if immediately {
            hand.stop()
            stopBand()
            // Keep the pointer through a one-frame reflow. If layout never
            // catches up, it fades on its own, without a timer or stale span.
            if handoff { root.tween("opacity", from: opacity, to: 0, duration: 0.14, delay: 0.06) }
        } else {
            root.tween("opacity", from: opacity, to: 0, duration: 0.19)
        }
    }

    private func stopBand() {
        for part in [band, left, right, sheen, reveal] { part.removeAllAnimations() }
        band.mask = nil
    }

    func present(_ cue: AgentTimelineCue, projection: AgentTimelineLayout.Projection,
                 bounds: CGRect, scale: CGFloat, animate: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        root.frame = bounds
        let resume = animate && cue.kind.isCommit && CACurrentMediaTime() < resumeUntil
        resumeUntil = 0
        if !animate { root.removeAllAnimations() }
        if !visible {
            let opacity = root.presentation()?.opacity ?? 0
            root.removeAllAnimations()
            root.opacity = 1
            if animate && !resume { root.tween("opacity", from: opacity, to: 1, duration: 0.15) }
        }
        let startTime = CACurrentMediaTime()
        let timing = hand.place(cue, projection: projection, bounds: bounds, scale: scale, startTime: startTime,
                                continuing: visible || resume, animate: animate)
        visible = true
        stopBand()
        band.isHidden = projection.rects.isEmpty
        guard !projection.rects.isEmpty else { return }
        let kind = cue.kind
        let accent = SkyInk.action
        let extent = projection.rects.reduce(CGRect.null) { $0.union($1) }
        band.frame = CGRect(x: 0, y: extent.minY, width: bounds.width, height: extent.height)
        for shape in [fill, marks, left, right] {
            shape.frame = band.bounds
            shape.contentsScale = scale
        }
        let tint = CGMutablePath(), stroke = CGMutablePath()
        let incoming = CGMutablePath(), outgoing = CGMutablePath()
        let join = kind == .join
        var lastChevron: CGFloat = -.infinity
        for rect in projection.rects {
            let x = rect.midX
            let height = rect.height
            let top = rect.minY - extent.minY
            if join {
                stroke.move(to: .init(x: x, y: 1))
                stroke.addLine(to: .init(x: x, y: height - 1))
                // The ticks keep every join visible at low zoom. Space the
                // pairs of folding brackets so dense batches stay readable.
                if x - lastChevron >= 16 {
                    for (path, sign) in [(incoming, -1.0), (outgoing, 1.0)] {
                        path.move(to: .init(x: x + sign * 6, y: height / 2 - 4))
                        path.addLine(to: .init(x: x + sign * 2, y: height / 2))
                        path.addLine(to: .init(x: x + sign * 6, y: height / 2 + 4))
                    }
                    lastChevron = x
                }
                continue
            }
            let w = rect.width == 0 ? (kind == .inspect ? CGFloat(9) : 2) : rect.width
            let frame = CGRect(x: x - w / 2, y: top, width: w, height: height)
            let corner = min(EditorTimelineClipGeometry.corner, height / 2, w / 2)
            tint.addRoundedRect(in: frame, cornerWidth: corner, cornerHeight: corner)
            if kind.isSelection {
                // Draw inside the face. Even at a seam, the dotted line
                // cannot bleed into the neighbouring clip's thumbnail.
                let outline = frame.insetBy(dx: min(0.7, w / 3), dy: 0.7)
                let radius = max(0, corner - 0.7)
                stroke.addRoundedRect(in: outline, cornerWidth: radius, cornerHeight: radius)
            } else if kind == .inspect {
                stroke.move(to: .init(x: x, y: 1))
                stroke.addLine(to: .init(x: x, y: height - 1))
                for y in [CGFloat(1), height - 1] {
                    stroke.move(to: .init(x: x - 3, y: y))
                    stroke.addLine(to: .init(x: x + 3, y: y))
                }
            } else {
                stroke.move(to: .init(x: frame.minX + min(0.7, w / 2), y: frame.maxY - 1))
                stroke.addLine(to: .init(x: frame.maxX - min(0.7, w / 2), y: frame.maxY - 1))
            }
        }
        fill.path = tint
        fill.fillColor = accent.withAlphaComponent(kind.isSelection ? 0.038 : 0.07).cgColor
        marks.path = stroke
        marks.lineWidth = kind.isCaption ? 2 : 1.4
        marks.strokeColor = accent.withAlphaComponent(kind == .prepare ? 0.45 : 0.96).cgColor
        marks.lineDashPattern = kind.isSelection ? [4, 3] : nil
        left.path = incoming
        right.path = outgoing
        for bracket in [left, right] {
            bracket.strokeColor = accent.cgColor
            bracket.lineWidth = 2
        }

        guard animate, cue.batchTotal == nil else { return }
        band.tween("opacity", from: 0, to: 1, duration: 0.13)
        if join {
            for (part, offset) in [(left, -8), (right, 8)] {
                part.tween("transform.translation.x", from: offset, to: 0, duration: 0.32, delay: timing.arrival)
            }
        } else if let scan = timing.scan {
            // Only the individual clip outlines are painted. The reveal
            // follows the pointer's stops without shading the gaps.
            reveal.frame = band.bounds
            beyondDrag.frame = .zero
            band.mask = reveal
            reveal.keys("bounds.size.width", values: scan.widths, times: scan.times,
                        duration: scan.duration, curves: scan.curves, startTime: startTime)
        } else if let start = projection.dragFrom {
            // The moving edge follows the tip, including when the range
            // spans several faces. Other ranges remain independently visible.
            let end = projection.tip.x
            reveal.frame = CGRect(x: 0, y: 0, width: end, height: band.bounds.height)
            beyondDrag.frame = CGRect(x: end + 1, y: 0, width: max(0, bounds.width - end - 1), height: band.bounds.height)
            band.mask = reveal
            reveal.tween("bounds.size.width", from: start, to: end,
                         duration: timing.drag, delay: timing.dragStart, curve: AgentPointerMotion.point, startTime: startTime)
        } else if kind == .listen || kind.isCaption || kind.isClip || kind == .prepare {
            // One soft pass inside the actual ranges. No looping playhead
            // or inferred percentage during an open-ended recognition job.
            let minX = max(extent.minX - 1, 0)
            sheen.frame = CGRect(x: minX, y: 0, width: max(4, extent.maxX - minX + 1), height: extent.height)
            sheen.colors = [accent.withAlphaComponent(0).cgColor, accent.withAlphaComponent(0.30).cgColor,
                            accent.withAlphaComponent(0).cgColor]
            sheenMask.frame = band.bounds.offsetBy(dx: -minX, dy: 0)
            sheenMask.path = tint
            sheenMask.contentsScale = scale
            let duration = kind == .prepare ? 1.1 : 0.57
            sheen.tween("locations", from: [0, 0, 0.13], to: [0.87, 1, 1], duration: duration)
            sheen.keys("opacity", values: [0, 1, 1, 0], times: [0, 0.18, 0.65, 1], duration: duration)
        }
    }
}

@MainActor
extension CALayer {
    fileprivate static var agentEase: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.24, 0.78, 0.22, 1)
    }

    fileprivate func tween(_ key: String, from: Any, to: Any, duration: Double, delay: Double = 0,
                           curve: CAMediaTimingFunction? = nil, startTime: CFTimeInterval? = nil) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve ?? CALayer.agentEase
        if delay > 0 || startTime != nil {
            animation.beginTime = convertTime(startTime ?? CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        add(animation, forKey: key)
    }

    fileprivate func keys(_ key: String, values: [Any], times: [NSNumber], duration: Double, delay: Double = 0,
                          curves: [CAMediaTimingFunction]? = nil, startTime: CFTimeInterval? = nil) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.timingFunctions = curves ?? Array(repeating: CALayer.agentEase, count: times.count - 1)
        if delay > 0 || startTime != nil {
            animation.beginTime = convertTime(startTime ?? CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        add(animation, forKey: key)
    }
}

// Match DogSCMotion's single-peak pointer profiles. Live feedback has a shorter
// travel budget than a narrated shot and can be interrupted by the next tool.
@MainActor
private enum AgentPointerMotion {
    static let point = timing(.pointerPoint)
    static let reach = timing(.pointerReach)
    static let flick = timing(.pointerFlick)

    private static func timing(_ curve: ZoomBezierCurve) -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(curve.x1), Float(curve.y1), Float(curve.x2), Float(curve.y2))
    }
}

@MainActor
private final class AgentTimelinePointer {
    struct Timing {
        let arrival: Double
        let drag: Double
        var dragStart: Double { arrival + 0.045 }
        struct Scan {
            let widths: [CGFloat]
            let times: [NSNumber]
            let duration: Double
            let curves: [CAMediaTimingFunction]
        }
        var scan: Scan?
    }

    private let cursor = CALayer()
    private let press = CALayer()
    private let arrow = CAShapeLayer()
    private let ripple = CALayer()
    private let tag = CALayer()
    private let star = CAShapeLayer()
    private let label = CATextLayer.timelineReadout()
    private var hadVisibleTarget = false

    func install(in layer: CALayer) {
        layer.addSublayer(ripple)
        ripple.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        ripple.cornerRadius = 12
        ripple.borderWidth = 1.7
        ripple.opacity = 0
        layer.addSublayer(tag)
        layer.addSublayer(cursor)
        cursor.addSublayer(press)
        press.addSublayer(arrow)
        tag.addSublayer(star)
        tag.addSublayer(label)
        var transform = CGAffineTransform(rotationAngle: -34 * .pi / 180).scaledBy(x: 0.30, y: 0.30)
        let tip = RoundedPointerOutline.path().copy(using: &transform)
        arrow.path = tip
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        arrow.shadowPath = tip
        arrow.shadowOpacity = 0.24
        arrow.shadowRadius = 2
        arrow.shadowOffset = CGSize(width: 0, height: 1)
        tag.cornerRadius = 10.5
        tag.cornerCurve = .continuous
        tag.shadowOpacity = 0.16
        tag.shadowRadius = 3
        tag.shadowOffset = CGSize(width: 0, height: 1.5)
        tag.borderWidth = 0.6
        tag.borderColor = NSColor.white.withAlphaComponent(0.42).cgColor
        let spark = CGMutablePath()
        spark.move(to: .init(x: 5, y: 0))
        for point in [CGPoint(x: 10, y: 5), CGPoint(x: 5, y: 10), CGPoint(x: 0, y: 5), CGPoint(x: 5, y: 0)] {
            spark.addQuadCurve(to: point, control: CGPoint(x: 5, y: 5))
        }
        star.path = spark
        star.frame = CGRect(x: 7, y: 5.5, width: 10, height: 10)
        label.alignmentMode = .center
        label.truncationMode = .end
    }

    func stop() {
        for part in [ripple, cursor, press, tag, label] { part.removeAllAnimations() }
    }

    func freezePosition() {
        cursor.position = cursor.presentation()?.position ?? cursor.position
        tag.position = tag.presentation()?.position ?? tag.position
    }

    func place(_ cue: AgentTimelineCue, projection: AgentTimelineLayout.Projection,
               bounds: CGRect, scale: CGFloat, startTime: CFTimeInterval, continuing: Bool, animate: Bool) -> Timing {
        let previous = cursor.presentation()?.position ?? cursor.position
        let previousTag = tag.presentation()?.position ?? tag.position
        stop()
        var tip = projection.tip
        let up = tip.y + 36 > bounds.height
        if cue.kind.isClip, up, let row = projection.rects.first(where: { $0.contains(tip) }), row.height > 4 {
            tip.y = row.minY + 1
        }
        let edge = projection.edge
        let inspection = cue.kind.isInspection
        let pointer = (inspection || cue.kind.isCommit || cue.kind.isSelection) && edge == nil
        // Resolve the text now too. CATextLayer may rasterize outside the
        // overlay's drawing appearance, for example after a theme change.
        let ink = SkyInk.inverse.usingColorSpace(.sRGB) ?? SkyInk.inverse
        let fill = SkyInk.action.cgColor
        tag.backgroundColor = fill
        arrow.fillColor = fill
        arrow.strokeColor = ink.cgColor
        star.fillColor = ink.cgColor
        ripple.borderColor = fill
        arrow.contentsScale = scale
        star.contentsScale = scale
        label.contentsScale = scale

        let title = text(for: cue, edge: edge)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let attributed = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: ink])
        let size = attributed.size()
        let width = min(ceil(size.width) + 30, max(bounds.width - 8, 30))
        tag.isHidden = bounds.width < 54
        tag.bounds = CGRect(x: 0, y: 0, width: width, height: 21)
        tag.shadowPath = CGPath(roundedRect: tag.bounds, cornerWidth: 10.5, cornerHeight: 10.5, transform: nil)
        label.frame = CGRect(x: 20, y: (21 - ceil(size.height)) / 2,
                             width: max(1, width - 28), height: ceil(size.height) + 1)
        if (label.string as? NSAttributedString) != attributed {
            label.string = attributed
            // Leave the badge solid while the verb changes. Dimming the
            // whole badge flashes the timeline thumbnails through it.
            if animate && continuing && cue.batchTotal == nil { label.tween("opacity", from: 0.56, to: 1, duration: 0.13) }
        }
        let left = tip.x + width + 16 > bounds.width
        let sx: CGFloat = left ? -1 : 1
        let sy: CGFloat = up ? -1 : 1
        arrow.setAffineTransform(CGAffineTransform(scaleX: sx, y: sy))
        press.isHidden = !pointer
        // Keep the verb on the scale, clear of track text, even when
        // the pointer is on a tightly packed row or near either edge.
        func badge(at point: CGPoint) -> CGPoint {
            let x = min(max(point.x, width / 2 + 3), bounds.width - width / 2 - 3)
            return CGPoint(x: x, y: 14)
        }
        tag.position = badge(at: tip)
        cursor.position = tip
        let leavingViewport = hadVisibleTarget && edge != nil && continuing
        let moving = hadVisibleTarget && pointer && continuing
        hadVisibleTarget = pointer
        guard animate else { return Timing(arrival: 0, drag: 0) }
        if !continuing { tag.tween("transform.scale", from: 0.94, to: 1, duration: 0.18) }
        guard pointer else {
            if leavingViewport {
                let start = CGPoint(x: tag.position.x + sx * 10, y: tag.position.y)
                tag.tween("position", from: NSValue(point: start), to: NSValue(point: tag.position),
                          duration: 0.18, curve: AgentPointerMotion.flick)
            }
            return Timing(arrival: 0, drag: 0)
        }

        // Always start from the presentation layer. A newer call can take
        // over in the middle of a glide without jumping to its old target.
        let contact = CGPoint(x: projection.reviewStops.first ?? projection.dragFrom ?? tip.x, y: tip.y)
        let start = moving ? previous : CGPoint(x: contact.x + sx * 7, y: contact.y + sy * 8)
        let tagStart = moving ? previousTag : badge(at: start)
        let distance = hypot(contact.x - start.x, contact.y - start.y)
        let travel = distance > 200 ? AgentPointerMotion.reach : AgentPointerMotion.point
        let scanning = cue.kind == .preview && projection.reviewStops.count > 1
        let approach = cue.batchTotal != nil ? 0.07 : scanning ? 0.14 : min(0.40, 0.16 + distance * 0.00046)
        let drag = projection.dragFrom == nil ? 0 : min(0.36, 0.20 + abs(contact.x - tip.x) * 0.00045)
        var timing = Timing(arrival: approach, drag: drag)
        if projection.reviewStops.count > 1 {
            // Hold on the recorded frame positions, sharing one clock for
            // the pointer and badge. A new operation can interrupt this path.
            var points = [start, contact]
            var times = [0.0, approach]
            var curves = [travel]
            var elapsed = approach
            var last = contact
            for x in projection.reviewStops.dropFirst() {
                let next = CGPoint(x: x, y: tip.y)
                let distance = abs(next.x - last.x)
                let hold = elapsed + (scanning ? 0.055 : 0.18)
                elapsed = hold + (scanning ? 0.115 : min(0.40, 0.20 + distance * 0.00046))
                times += [hold, elapsed]
                points += [last, next]
                curves += [CAMediaTimingFunction(name: .linear), distance > 200 ? AgentPointerMotion.reach : AgentPointerMotion.point]
                last = next
            }
            let keys = times.map { NSNumber(value: $0 / elapsed) }
            var badges = points.map(badge)
            badges[0] = tagStart
            for (part, path) in [(cursor, points), (tag, badges)] {
                part.keys("position", values: path.map { NSValue(point: $0) }, times: keys, duration: elapsed, curves: curves, startTime: startTime)
            }
            if scanning {
                let start = projection.rects.first?.minX ?? 0
                timing.scan = .init(widths: [start] + points.dropFirst().map(\.x), times: keys,
                                    duration: elapsed, curves: curves)
                return timing
            }
        } else if drag > 0 {
            let total = timing.dragStart + drag
            let times: [NSNumber] = [0, NSNumber(value: approach / total), NSNumber(value: timing.dragStart / total), 1]
            let curves = [travel, CAMediaTimingFunction(name: .linear), AgentPointerMotion.point]
            for (part, origin, point) in [(cursor, start, contact), (tag, tagStart, badge(at: contact))] {
                part.keys("position", values: [origin, point, point, part.position].map { NSValue(point: $0) },
                          times: times, duration: total, curves: curves, startTime: startTime)
            }
        } else {
            cursor.tween("position", from: NSValue(point: start), to: NSValue(point: tip), duration: approach, curve: travel, startTime: startTime)
            tag.tween("position", from: NSValue(point: tagStart), to: NSValue(point: tag.position), duration: approach, curve: travel, startTime: startTime)
        }
        // Reading is a hover. Only the selection and editing paths press down.
        guard !inspection, cue.batchTotal == nil else { return timing }
        ripple.position = contact
        ripple.tween("transform.scale", from: 0.32, to: 1.28, duration: 0.38, delay: approach, startTime: startTime)
        ripple.keys("opacity", values: [0, 0.80, 0], times: [0, 0.13, 1], duration: 0.38, delay: approach, startTime: startTime)
        let release = timing.dragStart + drag - approach + 0.06
        let duration = release + 0.14
        press.keys("transform.scale", values: [1, 0.812, 0.812, 1],
                   times: [0, NSNumber(value: 0.06 / duration), NSNumber(value: release / duration), 1],
                   duration: duration, delay: approach - 0.06, startTime: startTime)
        return timing
    }

    private func text(for cue: AgentTimelineCue, edge: AgentTimelineLayout.Projection.Edge?) -> String {
        let action: String = switch cue.kind {
        case .prepare: appLocalized("准备音频")
        case .marker: appLocalized("已添加标记")
        case .pointer: appLocalized("查看鼠标轨迹")
        case .motionPreview: appLocalized("预览动效")
        case .listen: appLocalized("检查口播")
        case .inspect: cue.spans.count == 1 ? appLocalized("查看画面")
            : String(format: appLocalized("查看 %lld 帧"), Int64(cue.spans.count))
        case .inspectClips: appLocalized("查看片段")
        case .preview: appLocalized("预选剪辑区间")
        case .cutting: appLocalized("正在剪辑")
        case .join: String(format: appLocalized("已剪 %lld 处"), Int64(cue.spans.count))
        case .captions: String(format: appLocalized("写入 %lld 条字幕"), Int64(cue.spans.count))
        case .checkingCaptions: appLocalized("核对字幕时间")
        case .correction: appLocalized("已校对字幕")
        case .placement:
            switch cue.target {
            case .audioClip: appLocalized("已添加音频")
            case .animation: appLocalized("已添加动效")
            case .videoClip: appLocalized("已添加视频")
            case .sticker: appLocalized("已添加贴图")
            case .mosaic: appLocalized("已添加效果")
            case .zoom: appLocalized("已添加缩放")
            case .screenMotion: appLocalized("已添加运镜")
            default: appLocalized("已插入主轨")
            }
        case .update: String(format: appLocalized("已调整 %lld 处"), Int64(cue.spans.count))
        case .removal: String(format: appLocalized("已移除 %lld 处"), Int64(cue.spans.count))
        }
        let base = "AI · " + action + (cue.batchTotal.map { "  \(cue.completedCuts ?? 0)/\($0)" } ?? "")
        switch edge {
        case .left(let time): return "‹ " + base + "  " + AgentBridgeServer.clock(time)
        case .right(let time): return base + "  " + AgentBridgeServer.clock(time) + " ›"
        case nil:
            if cue.kind == .inspect, cue.spans.count == 1, let time = cue.spans.first?.start {
                return base + "  " + AgentBridgeServer.clock(time)
            }
            return base
        }
    }
}
