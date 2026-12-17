import AppKit
import QuartzCore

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
        reveal.anchorPoint = CGPoint(x: 0, y: 0)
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
                 bounds: CGRect, scale: CGFloat, dark: Bool, animate: Bool) {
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
        let timing = hand.place(cue, projection: projection, bounds: bounds, scale: scale,
                                continuing: visible || resume, animate: animate, dark: dark)
        visible = true
        stopBand()
        band.isHidden = projection.rects.isEmpty
        guard let first = projection.rects.first, let last = projection.rects.last else { return }
        let kind = cue.kind
        let height = first.height
        let accent = kind.isCaption
            ? (dark ? NSColor(srgbRed: 0.36, green: 0.88, blue: 0.79, alpha: 1)
                    : NSColor(srgbRed: 0.00, green: 0.54, blue: 0.49, alpha: 1))
            : (dark ? NSColor(srgbRed: 0.71, green: 0.65, blue: 1.00, alpha: 1)
                    : NSColor(srgbRed: 0.36, green: 0.29, blue: 0.87, alpha: 1))
        band.frame = CGRect(x: 0, y: first.minY, width: bounds.width, height: height)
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
            let w = max(rect.width, kind == .inspect ? 9 : 2)
            let frame = CGRect(x: x - w / 2, y: 0, width: w, height: height)
            let corner = min(5, height / 2, w / 2)
            tint.addRoundedRect(in: frame, cornerWidth: corner, cornerHeight: corner)
            if kind.isSelection {
                stroke.addRoundedRect(in: frame, cornerWidth: corner, cornerHeight: corner)
            } else if kind == .inspect {
                stroke.move(to: .init(x: x, y: 1))
                stroke.addLine(to: .init(x: x, y: height - 1))
                for y in [CGFloat(1), height - 1] {
                    stroke.move(to: .init(x: x - 3, y: y))
                    stroke.addLine(to: .init(x: x + 3, y: y))
                }
            } else {
                stroke.move(to: .init(x: frame.minX + 0.6, y: height - 1))
                stroke.addLine(to: .init(x: frame.maxX - 0.6, y: height - 1))
            }
        }
        fill.path = tint
        fill.fillColor = accent.withAlphaComponent(kind == .prepare ? 0.075 : (kind.isSelection ? 0.19 : 0.13)).cgColor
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

        guard animate else { return }
        band.tween("opacity", from: 0, to: 1, duration: 0.13)
        if join {
            for (part, offset) in [(left, -8), (right, 8)] {
                part.tween("transform.translation.x", from: offset, to: 0, duration: 0.32, delay: timing.arrival)
            }
        } else if let start = projection.dragFrom, projection.rects.count == 1 {
            reveal.frame = band.bounds.insetBy(dx: -2, dy: -2)
            band.mask = reveal
            reveal.tween("bounds.size.width", from: start + 3, to: projection.tip.x + 4,
                         duration: timing.drag, delay: timing.arrival + 0.045)
        } else if kind == .listen || kind.isCaption || kind.isClip || kind == .prepare {
            // One soft pass inside the actual ranges. No looping playhead
            // or inferred percentage during an open-ended recognition job.
            let minX = max(first.minX - 1, 0)
            sheen.frame = CGRect(x: minX, y: 0, width: max(4, last.maxX - minX + 1), height: height)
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

    fileprivate func tween(_ key: String, from: Any, to: Any, duration: Double, delay: Double = 0) {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CALayer.agentEase
        if delay > 0 {
            animation.beginTime = convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        add(animation, forKey: key)
    }

    fileprivate func keys(_ key: String, values: [Any], times: [NSNumber], duration: Double, delay: Double = 0) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.timingFunctions = Array(repeating: CALayer.agentEase, count: times.count - 1)
        if delay > 0 {
            animation.beginTime = convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        add(animation, forKey: key)
    }
}

@MainActor
private final class AgentTimelinePointer {
    struct Timing {
        let arrival: Double
        let drag: Double
    }

    private let cursor = CALayer()
    private let press = CALayer()
    private let arrow = CAShapeLayer()
    private let ripple = CALayer()
    private let tag = CALayer()
    private let star = CAShapeLayer()
    private let label = CATextLayer()
    private var lastLabel = ""
    private var wasPointer = false
    private let indigo = NSColor(srgbRed: 0.33, green: 0.26, blue: 0.79, alpha: 1)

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
        let tip = CGMutablePath()
        tip.move(to: CGPoint(x: 0, y: 0))
        tip.addQuadCurve(to: CGPoint(x: 1.8, y: -0.1), control: CGPoint(x: 0.7, y: -0.85))
        tip.addLine(to: CGPoint(x: 15.7, y: 9))
        tip.addQuadCurve(to: CGPoint(x: 15, y: 11.1), control: CGPoint(x: 17.5, y: 10.5))
        tip.addLine(to: CGPoint(x: 9.2, y: 11.5))
        tip.addLine(to: CGPoint(x: 6.1, y: 17))
        tip.addQuadCurve(to: CGPoint(x: 4.1, y: 16.6), control: CGPoint(x: 4.7, y: 18.9))
        tip.addLine(to: CGPoint(x: -0.2, y: 1.5))
        tip.closeSubpath()
        arrow.path = tip
        arrow.strokeColor = NSColor.white.cgColor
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
        star.fillColor = NSColor.white.cgColor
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
               bounds: CGRect, scale: CGFloat, continuing: Bool, animate: Bool, dark: Bool) -> Timing {
        let previous = cursor.presentation()?.position ?? cursor.position
        let previousTag = tag.presentation()?.position ?? tag.position
        stop()
        var tip = projection.tip
        let up = tip.y + 36 > bounds.height
        if cue.kind.isClip, up, let row = projection.rects.first, row.height > 4 {
            tip.y = row.minY + 1
        }
        let edge = projection.edge
        let pointer = cue.kind != .prepare && edge == nil
        let color = dark ? NSColor(srgbRed: 0.41, green: 0.33, blue: 0.85, alpha: 1) : indigo
        tag.backgroundColor = color.cgColor
        arrow.fillColor = color.cgColor
        ripple.borderColor = (dark ? NSColor.white : color).cgColor
        arrow.contentsScale = scale
        star.contentsScale = scale
        label.contentsScale = scale

        let title = text(for: cue, edge: edge)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let attributed = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = attributed.size()
        let width = min(ceil(size.width) + 30, max(bounds.width - 8, 30))
        tag.isHidden = bounds.width < 54
        tag.bounds = CGRect(x: 0, y: 0, width: width, height: 21)
        tag.shadowPath = CGPath(roundedRect: tag.bounds, cornerWidth: 10.5, cornerHeight: 10.5, transform: nil)
        label.frame = CGRect(x: 20, y: (21 - ceil(size.height)) / 2,
                             width: max(1, width - 28), height: ceil(size.height) + 1)
        if lastLabel != title {
            label.string = attributed
            lastLabel = title
            // Leave the badge solid while the verb changes. Dimming the
            // whole badge flashes the timeline thumbnails through it.
            if animate && continuing { label.tween("opacity", from: 0.56, to: 1, duration: 0.13) }
        }
        let left = tip.x + width + 16 > bounds.width
        let sx: CGFloat = left ? -1 : 1
        let sy: CGFloat = up ? -1 : 1
        arrow.setAffineTransform(CGAffineTransform(scaleX: sx, y: sy))
        press.isHidden = !pointer
        let gap: CGFloat = pointer ? 11 : 6
        // Give the badge its own path so a change of side near an edge
        // cannot jump or carry it off-screen during a long drag.
        func badge(at point: CGPoint) -> CGPoint {
            let proposed = point.x + sx * (gap + width / 2)
            let x = min(max(proposed, width / 2 + 3), bounds.width - width / 2 - 3)
            let y = min(max(point.y + (pointer ? 23 * sy : 0), 12), bounds.height - 12)
            return CGPoint(x: x, y: y)
        }
        tag.position = badge(at: tip)
        cursor.position = tip
        let leavingViewport = wasPointer && edge != nil && continuing
        let moving = wasPointer && pointer && continuing
        wasPointer = pointer
        guard animate else { return Timing(arrival: 0, drag: 0) }
        if !continuing { tag.tween("transform.scale", from: 0.94, to: 1, duration: 0.18) }
        guard pointer else {
            if leavingViewport {
                let start = CGPoint(x: tag.position.x + sx * 10, y: tag.position.y)
                tag.tween("position", from: NSValue(point: start), to: NSValue(point: tag.position), duration: 0.18)
            }
            return Timing(arrival: 0, drag: 0)
        }

        // Always start from the presentation layer. A newer call can take
        // over in the middle of a glide without jumping to its old target.
        let contact = CGPoint(x: projection.dragFrom ?? tip.x, y: tip.y)
        let start = moving ? previous : CGPoint(x: contact.x + sx * 7, y: contact.y + sy * 8)
        let tagStart = moving ? previousTag : badge(at: start)
        let distance = hypot(contact.x - start.x, contact.y - start.y)
        let approach = moving ? min(0.28, 0.11 + distance * 0.00022) : 0.16
        let drag = projection.dragFrom == nil ? 0 : min(0.36, 0.19 + abs(contact.x - tip.x) * 0.00045)
        if drag > 0 {
            let total = approach + 0.045 + drag
            let times: [NSNumber] = [0, NSNumber(value: approach / total), NSNumber(value: (approach + 0.045) / total), 1]
            for (part, origin, point) in [(cursor, start, contact), (tag, tagStart, badge(at: contact))] {
                part.keys("position", values: [origin, point, point, part.position].map { NSValue(point: $0) },
                          times: times, duration: total)
            }
        } else {
            cursor.tween("position", from: NSValue(point: start), to: NSValue(point: tip), duration: approach)
            tag.tween("position", from: NSValue(point: tagStart), to: NSValue(point: tag.position), duration: approach)
        }
        if cue.kind.isCommit || cue.kind.isSelection || cue.kind == .inspect || cue.kind == .inspectClips {
            ripple.position = contact
            ripple.tween("transform.scale", from: 0.32, to: 1.28, duration: 0.38, delay: approach)
            ripple.keys("opacity", values: [0, 0.80, 0], times: [0, 0.13, 1], duration: 0.38, delay: approach)
            press.keys("transform.scale", values: [1, 0.80, 1.035, 1], times: [0, 0.25, 0.72, 1],
                       duration: 0.27, delay: approach - 0.045)
        }
        return Timing(arrival: approach, drag: drag)
    }

    private func text(for cue: AgentTimelineCue, edge: AgentTimelineLayout.Projection.Edge?) -> String {
        let action: String = switch cue.kind {
        case .prepare: appLocalized("准备音频")
        case .listen: appLocalized("检查口播")
        case .inspect: appLocalized("查看画面")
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
        let base = "AI · " + action
        switch edge {
        case .left(let time): return "‹ " + base + "  " + AgentBridgeServer.clock(time)
        case .right(let time): return base + "  " + AgentBridgeServer.clock(time) + " ›"
        case nil: return base
        }
    }
}
