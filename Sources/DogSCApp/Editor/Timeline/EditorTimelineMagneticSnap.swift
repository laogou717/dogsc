import AppKit
import Observation
import RecorderCore
import SwiftUI

@MainActor
@Observable
final class EditorTimelineMagneticSnap {
    private(set) var targetTime: TimeInterval?
    @ObservationIgnored private var candidates: [TimeInterval]?
    @ObservationIgnored private var heldOffset: TimeInterval = 0
    @ObservationIgnored private var suppressed: Set<TimeInterval> = []

    func reset() {
        candidates = nil
        suppressed.removeAll()
        release()
    }

    private func release() {
        if targetTime != nil { targetTime = nil }
        heldOffset = 0
    }

    func resolve(_ proposed: TimeInterval, offsets: [TimeInterval], initial: [TimeInterval],
                 pointsPerSecond: Double, modifiers: NSEvent.ModifierFlags,
                 targets: () -> [TimeInterval]) -> TimeInterval {
        guard proposed.isFinite, pointsPerSecond > 0 else { return proposed }
        let capture = 7 / pointsPerSecond
        let escape = 14 / pointsPerSecond
        if candidates == nil {
            candidates = Array(Set(targets().filter(\.isFinite))).sorted()
            suppressed = Set((candidates ?? []).filter { point in
                initial.contains { abs($0 - point) < 0.000_01 }
            })
        }
        suppressed = suppressed.filter { point in
            offsets.contains { abs(proposed + $0 - point) <= escape }
        }
        if !modifiers.intersection([.option, .command, .shift]).isEmpty { release(); return proposed }
        let points = candidates ?? []
        var best: (distance: Double, time: Double, offset: Double)?
        for offset in offsets {
            let position = proposed + offset
            var lo = 0, hi = points.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if points[mid] < position { lo = mid + 1 } else { hi = mid }
            }
            for direction in [-1, 1] {
                var index = direction < 0 ? lo - 1 : lo
                while points.indices.contains(index) {
                    let point = points[index]
                    index += direction
                    let distance = abs(point - position)
                    guard distance <= capture, distance < (best?.distance ?? .infinity) else { break }
                    if suppressed.contains(point) { continue }
                    if let anchor = initial.first {
                        let fromEdge = point - (anchor + offset)
                        if abs(fromEdge) <= capture, abs(fromEdge) > 0.000_01,
                           fromEdge * (proposed - anchor) <= 0 { continue }
                    }
                    best = (distance, point, offset)
                    break
                }
            }
        }
        if let targetTime, offsets.contains(heldOffset) {
            let heldDistance = abs(proposed + heldOffset - targetTime)
            if heldDistance <= escape {
                guard let best, best.distance < heldDistance,
                      best.distance < 0.5 / pointsPerSecond || best.distance + 2 / pointsPerSecond < heldDistance
                else { return targetTime - heldOffset }
            }
        }
        guard let best else { release(); return proposed }
        heldOffset = best.offset
        if targetTime != best.time {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        targetTime = best.time
        return best.time - best.offset
    }

    func validate(edges: [TimeInterval]) {
        guard let targetTime else { return }
        if !edges.contains(where: { abs($0 - targetTime) < 0.000_1 }) { release() }
    }
}

extension EditorTimelineView {
    private var snapExcludedIDs: Set<UUID> {
        var ids: Set<UUID> = []
        switch gestureOwnership.activeIntent {
        case let .primaryMove(id), let .primaryTrim(id, _), let .primaryRetime(id), let .zoomMove(id),
             let .zoomResize(id, _), let .motion(_, id, _), let .overlay(_, id, _):
            ids.insert(id)
        default: break
        }
        if let origin = motionGestureOrigin {
            ids.formUnion(origin.partnerOrigins.map(\.id))
        }
        if let drag = overlayTimelineDrag { ids.formUnion(drag.rippleFollowerIDs) }
        return ids
    }

    var markerSnapPoints: [TimeInterval] {
        guard isSnappingEnabled, !editorStore.project.recordingMarkers.isEmpty else { return [] }
        let moving: UUID? = if case let .marker(id) = gestureOwnership.activeIntent { id } else { nil }
        return EditorRecordingMarker.snapPoints(recordingMarkers, excluding: moving)
    }

    private func magneticTargets(duration: TimeInterval) -> [TimeInterval] {
        let excluded = snapExcludedIDs
        let segments = primaryDisplaySegments
        let resizingTail = overlayTimelineDrag?.isFreezeFrame == true && overlayTimelineDrag?.mode == .trailing
            && segments.last?.media?.stillRole == .overlayTail
        var points: [Double] = resizingTail ? [0] : [0, duration]
        for clip in segments where !excluded.contains(clip.id) {
            points.append(clip.outputStart)
            if !resizingTail || clip.id != segments.last?.id { points.append(clip.outputEnd) }
        }
        let timeline = editorStore.project.timeline
        if showsZoomTimeline {
            for clip in timeline.zoomClips where !excluded.contains(clip.id) {
                points += [clip.startTime, clip.endTime]
            }
        }
        if showsScreenMotionTimeline {
            for clip in timeline.screenMotionClips where !excluded.contains(clip.id) {
                points += [clip.timing.startTime, clip.timing.endTime]
            }
        }
        if showsCameraMotionTimeline {
            for clip in timeline.cameraMotionClips where !excluded.contains(clip.id) {
                points += [clip.timing.startTime, clip.timing.endTime]
            }
        }
        for clip in overlayTimelineClips where !excluded.contains(clip.id) {
            points += [clip.timing.startTime, clip.timing.endTime]
        }
        if showsKeyboardRow {
            for clip in keyboardRowClips {
                if case let .keyboardTrim(id, _) = gestureOwnership.activeIntent, id == clip.id { continue }
                points += [clip.startTime, clip.endTime]
            }
        }
        points += markerSnapPoints
        if gestureOwnership.activeIntent != .scrub { points.append(playbackTime) }
        return points.filter { $0 >= 0 && $0 <= duration }
    }

    func magneticTime(_ time: TimeInterval, width: CGFloat, duration: TimeInterval,
                      offsets: [TimeInterval] = [0], initial: [TimeInterval] = [],
                      legalTargets: ClosedRange<TimeInterval>? = nil,
                      modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) -> TimeInterval {
        guard isSnappingEnabled else { timelineSnap.reset(); return time }
        return timelineSnap.resolve(time, offsets: offsets, initial: initial,
            pointsPerSecond: Double(width) / max(duration, 0.001), modifiers: modifiers) {
                let targets = magneticTargets(duration: duration)
                guard let legalTargets else { return targets }
                return targets.filter(legalTargets.contains)
            }
    }

    func magneticDelta(_ delta: TimeInterval, start: TimeInterval, end: TimeInterval,
                       mode: EditorMotionTimelineEditMode, width: CGFloat, duration: TimeInterval,
                       followingEndOffsets: [TimeInterval] = []) -> TimeInterval {
        let offsets = mode.movingEdges(start: 0, end: end - start, followingEndOffsets: followingEndOffsets)
        return magneticTime(start + delta, width: width, duration: duration,
            offsets: offsets, initial: [start, end] + followingEndOffsets.map { end + $0 }) - start
    }

    func magneticGuide(width: CGFloat, duration: TimeInterval) -> some View {
        EditorTimelineMagneticGuideOverlay(
            snap: timelineSnap,
            isActive: gestureOwnership.activeIntent != nil || draggedPrimarySegmentID != nil,
            width: width,
            duration: duration,
            height: max(timelineCanvasHeight - timelineRulerHeight, 0),
            rulerHeight: timelineRulerHeight
        )
    }
}

private struct EditorTimelineMagneticGuideOverlay: View {
    let snap: EditorTimelineMagneticSnap
    let isActive: Bool
    let width: CGFloat
    let duration: TimeInterval
    let height: CGFloat
    let rulerHeight: CGFloat

    var body: some View {
        if let time = snap.targetTime, isActive {
            Path { path in
                path.move(to: CGPoint(x: 0.5, y: 0))
                path.addLine(to: CGPoint(x: 0.5, y: height))
            }
            .stroke(EditorTheme.accent.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            .frame(width: 1, height: height)
            .overlay(alignment: .top) {
                EditorSnapPulse(color: EditorTheme.accent).id(time)
            }
            .offset(x: CGFloat(time / max(duration, 0.001)) * width - 0.5, y: rulerHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .zIndex(40)
        }
    }
}

private struct EditorSnapPulse: View {
    let color: Color
    @State private var landed = false

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(landed ? 0 : 0.6), lineWidth: 1.5)
                .frame(width: landed ? 14 : 5, height: landed ? 14 : 5)
            Circle().fill(color).frame(width: 6, height: 6)
        }
        .frame(width: 18, height: 18)
        .offset(y: -6)
        .onAppear {
            guard !RecorderMotion.reduces else { landed = true; return }
            withAnimation(.easeOut(duration: 0.23)) { landed = true }
        }
    }
}
