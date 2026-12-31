import Foundation
import RecorderCore

extension AgentTimelineWork.Action {
    var isCommit: Bool {
        switch self {
        case .join, .captions, .correction, .placement, .update, .removal, .marker: true
        case .prepare, .listen, .inspect, .inspectClips, .preview, .cutting, .checkingCaptions, .pointer, .motionPreview: false
        }
    }
    var isCaption: Bool { self == .captions || self == .correction || self == .checkingCaptions }
    var isSelection: Bool { self == .preview || self == .cutting }
    var isClip: Bool { self == .inspectClips || self == .motionPreview || self == .placement || self == .update || self == .removal }
    var isInspection: Bool { self == .inspect || self == .inspectClips || self == .listen || self == .checkingCaptions || self == .pointer || self == .motionPreview }
    var acknowledgment: TimeInterval { isInspection ? 2.4 : isCommit ? 1.14 : 0.82 }
}

/// A highlight is a snapshot of a real tool call on one particular edit.
/// Nothing in this path can move the playhead, select a clip or mutate a project.
struct AgentTimelineCue: Equatable {
    let call: UUID
    let kind: AgentTimelineWork.Action
    let targets: [EditorSelection]
    var target: EditorSelection? { targets.count == 1 ? targets[0] : nil }
    let duration: Double
    let revision: UInt64
    private(set) var spans: [AgentTimelineWork.Span]
    private(set) var batchTotal: Int?
    private(set) var completedCuts: Int?

    init?(_ work: AgentTimelineWork) {
        guard work.phase == .resolved || work.phase == .succeeded else { return nil }
        let complete = work.phase == .succeeded
        guard let action = AgentTimelineWork.Action(work.method, completed: complete) else { return nil }
        kind = action
        call = work.call
        targets = work.targets
        if kind.isCommit {
            guard complete, let commit = work.commit else { return nil }
            revision = commit.revision
            duration = commit.duration
            spans = commit.spans
        } else {
            revision = work.revision
            duration = work.duration
            if kind == .cutting, let processed = work.processedCuts {
                // The worker removes ranges from right to left. While it
                // starts, point at the first range about to be processed.
                batchTotal = work.spans.count
                completedCuts = processed
                spans = Array(work.spans.suffix(max(1, processed)))
            } else {
                spans = work.reviewedTime.map { [.init(start: $0, end: $0)] } ?? work.spans
            }
        }
        guard duration.isFinite, duration > 0, !spans.isEmpty else { return nil }
    }

    /// A fast burst of reads can all fit in a single glide. Keep the real
    /// positions, without queuing clicks long after the calls have ended.
    func includingReads(from previous: Self?) -> Self {
        guard let previous, previous.kind == kind, previous.revision == revision,
              previous.duration == duration, previous.call != call,
              kind == .listen || kind == .inspect else { return self }
        var cue = self
        cue.spans = (previous.spans + spans).suffix(36).sorted { $0.start < $1.start }
        return cue
    }
}

/// Coalesce a burst around the latest read. An edit takes priority
/// immediately, even when the previous read hasn't finished its animation.
struct AgentTimelineFocus {
    private(set) var current: AgentTimelineCue?
    private var pending: AgentTimelineCue?
    private var holdUntil: TimeInterval = 0
    private var expires: TimeInterval?

    var deadline: TimeInterval? { pending != nil ? holdUntil : expires }

    mutating func receive(_ work: AgentTimelineWork, now: TimeInterval) {
        guard work.phase != .started else { return }
        guard let cue = AgentTimelineCue(work) else {
            if pending?.call == work.call { pending = nil }
            if current?.call == work.call {
                current = nil
                expires = nil
                holdUntil = now
            }
            return
        }
        if let current, cue.revision < current.revision { return }
        // A slow, older read ending must not reclaim the cursor from a
        // more recent inspection. All reads publish a resolved event first.
        if work.phase == .succeeded && !cue.kind.isCommit && current?.call != cue.call { return }
        if current == cue || (work.phase == .succeeded && !cue.kind.isCommit &&
            current?.kind == cue.kind && current?.call == cue.call) {
            if !work.isActive { expires = now + cue.kind.acknowledgment }
            return
        }
        if let current, current.call != cue.call, now < holdUntil, current.revision == cue.revision,
           !cue.kind.isCommit, !cue.kind.isSelection {
            pending = cue.includingReads(from: pending)
            return
        }
        show(cue, now: now, finished: !work.isActive)
    }

    mutating func advance(now: TimeInterval, active: [AgentTimelineWork]) {
        if let pending, now >= holdUntil {
            show(pending, now: now, finished: !active.contains { $0.call == pending.call })
        } else if let expires, now >= expires {
            self = Self()
        }
        // A long background analysis can outlive a short, concurrent look at a frame.
        if current == nil, let activeCue = active.reversed().lazy.compactMap(AgentTimelineCue.init).first {
            show(activeCue, now: now, finished: false)
        }
    }

    private mutating func show(_ cue: AgentTimelineCue, now: TimeInterval, finished: Bool) {
        current = cue
        pending = nil
        // A selection needs the full approach + press + drag before a read
        // can take over. A committed edit still interrupts immediately.
        let hold = cue.kind.isSelection ? cue.kind.acknowledgment
            : cue.kind.isCommit ? 0.62 : cue.kind.isInspection ? 0.42 : 0.15
        holdUntil = now + hold
        expires = finished ? now + cue.kind.acknowledgment : nil
    }
}

/// All distances are in viewport points, measured downwards from the ruler.
/// The entire document can be many screens wide at high zoom.
struct AgentTimelineLayout: Equatable {
    var revision: UInt64
    var duration: Double
    var documentWidth: CGFloat
    var ruler: CGFloat
    var primaryTop: CGFloat
    var primaryHeight: CGFloat
    var subtitleHeight: CGFloat?
    var waveformOnly: Bool
    var tracks: [Track] = []
    var primarySegments: [ResolvedRecordingSegment] = []

    /// Reference the editor's already packed rows. Looking up a single
    /// placed clip uses the same ID index as hit testing, even in stacked lanes.
    struct Track: Equatable {
        enum Kind: Equatable { case zoom, screenMotion, cameraMotion, post(TimelineLane) }
        let kind: Kind
        let top: CGFloat
        let rowHeight: CGFloat
        var rows: [EditorTimelineOverlayRow] = []
        var generation: UInt64 = 0

        static func == (lhs: Track, rhs: Track) -> Bool {
            lhs.kind == rhs.kind && lhs.top == rhs.top && lhs.rowHeight == rhs.rowHeight &&
                lhs.generation == rhs.generation && lhs.rows.count == rhs.rows.count
        }

        func range(for target: EditorSelection) -> ClosedRange<CGFloat>? {
            let index: Int
            switch (kind, target) {
            case (.zoom, .zoom), (.screenMotion, .screenMotion), (.cameraMotion, .cameraMotion): index = 0
            case (.post, _):
                guard let row = rows.firstIndex(where: { $0.includes(target) }) else { return nil }
                index = row
            default: return nil
            }
            let start = top + CGFloat(index) * rowHeight
            let inset = TimelineRowMetrics.inset(for: rowHeight)
            return (start + inset)...(start + rowHeight - inset)
        }
    }

    struct Projection: Equatable {
        enum Edge: Equatable { case left(Double), right(Double) }
        var rects: [CGRect]
        var tip: CGPoint
        var dragFrom: CGFloat?
        var edge: Edge?
        // For a contact sheet, visit a few real, visible sample positions.
        // Never interpolate fake inspection events or move the playhead.
        var reviewStops: [CGFloat] = []
    }

    func project(_ cue: AgentTimelineCue, width: CGFloat, offset: CGFloat) -> Projection? {
        guard cue.revision == revision, abs(cue.duration - duration) < 0.001,
              duration > 0, documentWidth > 0, width > 2 else { return nil }
        let fallback = track(for: cue.kind)
        let scale = documentWidth / CGFloat(duration)
        var rects: [CGRect] = []
        var nearest: (distance: CGFloat, edge: Projection.Edge)?
        var focus: CGRect?
        var best = CGFloat.infinity
        let viewport = CGRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        let isRange = cue.kind.isSelection || cue.kind == .listen || cue.kind == .prepare
        let paired = cue.targets.count == cue.spans.count

        for (index, span) in cue.spans.enumerated() {
            let left = CGFloat(span.start) * scale - offset
            let right = CGFloat(span.end) * scale - offset
            if right < 0 {
                if -right < (nearest?.distance ?? .infinity) { nearest = (-right, .left(span.end)) }
                continue
            }
            if left > width {
                if left - width < (nearest?.distance ?? .infinity) { nearest = (left - width, .right(span.start)) }
                break
            }
            let target = paired ? cue.targets[index] : nil
            let lane = target.flatMap(row) ?? fallback
            let interval = CGRect(x: left, y: lane.lowerBound, width: max(0, right - left),
                                  height: lane.upperBound - lane.lowerBound)
            if isRange, !primarySegments.isEmpty, right > left {
                // Preserve an exact partial cut inside a clip. At each seam
                // intersect with the same face the filmstrip actually draws.
                let lower = max(span.start, offset / scale)
                let upper = min(span.end, (offset + width) / scale)
                guard upper > lower else { continue }
                let indices = EditorTimelineViewportPresentation.visibleIntervalIndices(
                    in: primarySegments, timeRange: lower...upper,
                    startTime: \.outputStart, endTime: \.outputEnd)
                for i in indices {
                    let segment = primarySegments[i]
                    let frame = CGRect(x: segment.outputStart * scale - offset, y: interval.minY,
                                       width: max(1, segment.outputDuration * scale), height: interval.height)
                    let rect = EditorTimelineClipGeometry.face(frame).intersection(interval).intersection(viewport)
                    if rect.width > 0 { rects.append(rect) }
                }
            } else if right > left {
                var frame = interval
                if (cue.kind.isClip || cue.kind.isCaption), lane != underRuler {
                    frame = EditorTimelineClipGeometry.selectableFace(frame, selection: target)
                }
                let clipped = frame.intersection(viewport)
                if clipped.width > 0 { rects.append(clipped) }
            } else {
                // A review sample or committed join marks an instant.
                rects.append(interval)
            }
        }
        for rect in rects {
            let distance = abs(rect.midX - width / 2)
            if distance < best { best = distance; focus = rect }
        }
        guard let focus else {
            guard let nearest else { return nil }
            let x: CGFloat = if case .left = nearest.edge { 0 } else { width }
            return Projection(rects: [], tip: CGPoint(x: x, y: fallback.lowerBound), edge: nearest.edge)
        }
        let y = cue.kind.isCaption || cue.kind.isClip ? focus.maxY - 1 : focus.minY + focus.height * 0.36
        if cue.batchTotal != nil, let latest = rects.first {
            return Projection(rects: rects, tip: CGPoint(x: latest.midX, y: y))
        }
        if cue.kind == .preview, cue.spans.count >= 3, rects.count >= 3 {
            // Visit real right edges. A long interval split by the filmstrip
            // is one gesture, not a series of clicks on the individual faces.
            var stops = [CGFloat]()
            var end = rects[0].maxX
            for rect in rects.dropFirst() {
                if rect.minX > end + 2 * EditorTimelineClipGeometry.halfGap + 0.01 { stops.append(end) }
                end = max(rect.maxX, end)
            }
            stops.append(end)
            if stops.count >= 3, end - stops[0] > 32 {
                let visits = stops.count <= 4 ? stops : (0...3).map { stops[$0 * (stops.count - 1) / 3] }
                return Projection(rects: rects, tip: CGPoint(x: end, y: y), reviewStops: visits)
            }
        }
        if cue.kind == .inspect || (cue.kind == .listen && cue.spans.count > 1), rects.count > 1,
           let first = rects.first?.midX, let last = rects.last?.midX, last - first > 32 {
            let middle = rects[rects.count / 2].midX
            let stops = middle - first > 32 && last - middle > 32 ? [first, middle, last] : [first, last]
            return Projection(rects: rects, tip: CGPoint(x: last, y: y), reviewStops: stops)
        }
        // Sweep only through the focused, contiguous group. Other cuts get
        // static outlines, never a simulated drag across an untouched gap.
        if cue.kind.isSelection, focus.width > 0 {
            var start = focus.minX, end = focus.maxX
            let gap = 2 * EditorTimelineClipGeometry.halfGap + 0.01
            for rect in rects.reversed() where rect.minX < start {
                guard rect.maxX >= start - gap else { break }
                start = rect.minX
            }
            for rect in rects where rect.maxX > end {
                guard rect.minX <= end + gap else { break }
                end = rect.maxX
            }
            if end - start > 16, end - start < width * 0.75 {
                return Projection(rects: rects, tip: CGPoint(x: end, y: y), dragFrom: start)
            }
        }
        return Projection(rects: rects, tip: CGPoint(x: focus.minX, y: y))
    }

    func row(_ target: EditorSelection) -> ClosedRange<CGFloat>? {
        if case .primarySegment = target { return (primaryTop + EditorTimelineClipGeometry.pictureInset)...(primaryTop + primaryHeight - EditorTimelineClipGeometry.pictureInset) }
        for track in tracks {
            if let range = track.range(for: target) { return range }
        }
        return nil
    }

    private var underRuler: ClosedRange<CGFloat> { (ruler - 3)...ruler }

    private func track(for kind: AgentTimelineWork.Action) -> ClosedRange<CGFloat> {
        // Hidden, deleted and folded clips have no reliable onscreen row.
        if kind == .marker { return 2...max(3, min(ruler, TimelineMarkerStrip.height) - 2) }
        if kind.isClip { return underRuler }
        if kind.isCaption {
            // The subtitle lane can be hidden or just about to appear.
            // Mark time under the ruler without opening a lane for the user.
            guard let subtitleHeight else { return underRuler }
            let top = tracks.first { $0.kind == .post(.subtitles) }?.top ?? ruler
            let inset = TimelineRowMetrics.inset(for: subtitleHeight)
            return (top + inset)...(top + subtitleHeight - inset)
        }
        let bottom = primaryTop + primaryHeight - EditorTimelineClipGeometry.pictureInset
        if (kind == .listen || kind == .prepare) && !waveformOnly {
            let band = EditorTimelineClipGeometry.waveformBand(in: CGRect(x: 0, y: primaryTop + EditorTimelineClipGeometry.pictureInset, width: 1, height: primaryHeight - 2 * EditorTimelineClipGeometry.pictureInset))
            return band.minY...band.maxY
        }
        return (primaryTop + EditorTimelineClipGeometry.pictureInset)...bottom
    }
}

extension EditorTimelineView {
    func agentTimelineLayout(duration: Double, width: CGFloat) -> AgentTimelineLayout {
        var top = timelineRulerHeight
        var tracks: [AgentTimelineLayout.Track] = []
        func append(_ lanes: [TimelineLane]) {
            for lane in lanes {
                if lane.holdsClips {
                    tracks.append(.init(kind: .post(lane), top: top, rowHeight: rowPitch(for: lane),
                                        rows: laneRows(lane), generation: derivedPresentationCache.overlayGeneration))
                }
                top += laneHeight(lane)
            }
        }
        let upper = upperLanes
        append(upper)
        let primaryTop = top
        top += primaryTimelineHeight
        if showsCameraSyncTimeline { top += cameraSyncTimelineHeight }
        if motionGroupFolded { top += motionTimelineHeight }
        if showsZoomTimeline {
            tracks.append(.init(kind: .zoom, top: top, rowHeight: zoomTimelineHeight))
            top += zoomTimelineHeight
        }
        if showsScreenMotionTimeline {
            tracks.append(.init(kind: .screenMotion, top: top, rowHeight: motionTimelineHeight))
            top += motionTimelineHeight
        }
        if showsCameraMotionTimeline {
            tracks.append(.init(kind: .cameraMotion, top: top, rowHeight: motionTimelineHeight))
            top += motionTimelineHeight
        }
        append(lowerLanes)
        return .init(revision: editorStore.timelineRevision, duration: duration, documentWidth: width,
                     ruler: timelineRulerHeight, primaryTop: primaryTop, primaryHeight: primaryTimelineHeight,
                     subtitleHeight: upper.contains(.subtitles) ? rowPitch(for: .subtitles) : nil,
                     waveformOnly: usesWaveformClips, tracks: tracks, primarySegments: primaryDisplaySegments)
    }
}
