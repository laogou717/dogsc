import AppKit
import RecorderCore
import SwiftUI

/// A move changes the slot under the cursor at each crossed midpoint. Animate
/// the clip's common parent, keeping labels, frames and sound phase-locked.
/// The next move starts from the position actually on screen, even in reverse.
@MainActor
final class TimelineReflow {
    private static let duration = 0.265
    static let animation = Animation.timingCurve(0.20, 0.82, 0.22, 1, duration: duration)
    private static let curve = CAMediaTimingFunction(controlPoints: 0.20, 0.82, 0.22, 1)

    private struct Slot {
        let layer: CALayer
        let destination: CGPoint
    }
    private var slots = [EditorSelection: Slot]()
    private var current = Set<EditorSelection>()
    private let animate: Bool
    let sources: [UUID: TimeInterval]
    let moving: UUID

    init(segments: [ResolvedRecordingSegment], moving: UUID, animated: Bool) {
        self.moving = moving
        sources = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0.outputStart) })
        animate = animated
    }

    func place(_ id: EditorSelection, at point: CGPoint, in root: CALayer) -> CALayer {
        current.insert(id)
        let old = slots[id]
        let group = old?.layer ?? CALayer()
        if old == nil {
            // Pass over the vacant slot while the neighbouring clip moves.
            group.zPosition = 2.5
            root.addSublayer(group)
        }
        if let old, old.destination != point, animate {
            let displayed = group.presentation()?.position ?? group.position
            let offset = CGPoint(x: displayed.x + old.destination.x - point.x,
                                 y: displayed.y + old.destination.y - point.y)
            if abs(offset.x) > 0.2 || abs(offset.y) > 0.2 {
                let glide = CABasicAnimation(keyPath: "position")
                glide.fromValue = offset
                glide.toValue = CGPoint.zero
                glide.duration = Self.duration
                glide.timingFunction = Self.curve
                group.add(glide, forKey: "shift")
            } else {
                group.removeAnimation(forKey: "shift")
            }
        }
        slots[id] = Slot(layer: group, destination: point)
        return group
    }

    func finish() {
        for id in slots.keys where !current.contains(id) {
            slots.removeValue(forKey: id)?.layer.removeFromSuperlayer()
        }
        current.removeAll(keepingCapacity: true)
    }

    /// Sample the existing mix at its original time. The visible cut is only
    /// translated during a reorder. Rebuilding the mix at each slot would both
    /// stall the pointer and briefly draw the previous neighbour's waveform.
    func peaks(for segment: ResolvedRecordingSegment, frame: CGRect, viewport: CGRect,
               envelope: WaveformEnvelopeResult?, scale: CGFloat, expanded: Bool) -> CGPath? {
        guard let start = sources[segment.id], let envelope, envelope.samples.count > 1 else { return nil }
        let inset = min(5, frame.width * 0.22)
        let step = envelope.request.duration * scale / CGFloat(envelope.samples.count - 1)
        let x = frame.minX + (envelope.request.start - start) * scale
        guard step > 0 else { return nil }
        let first = max(0, Int(ceil((max(frame.minX + inset, viewport.minX) - x) / step)))
        let last = min(envelope.samples.count - 1, Int(floor((min(frame.maxX - inset, viewport.maxX) - x) / step)))
        guard first < last else { return nil }
        let shape = WaveformEnvelopeShape(samples: Array(envelope.samples[first...last]), expansion: expanded ? 1 : 0)
        return shape.path(in: CGRect(x: 0, y: 0, width: CGFloat(last - first) * step, height: frame.height))
            .offsetBy(dx: x + CGFloat(first) * step, dy: frame.minY).cgPath
    }
}
