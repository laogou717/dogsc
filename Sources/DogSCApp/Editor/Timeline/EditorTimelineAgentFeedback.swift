import Foundation

extension AgentTimelineWork.Action {
    var isCommit: Bool {
        switch self {
        case .join, .captions, .correction, .placement, .update, .removal: true
        case .prepare, .listen, .inspect, .inspectClips, .preview, .cutting, .checkingCaptions: false
        }
    }
    var isCaption: Bool { self == .captions || self == .correction || self == .checkingCaptions }
    var isSelection: Bool { self == .preview || self == .cutting }
    var isClip: Bool { self == .inspectClips || self == .placement || self == .update || self == .removal }
    var isInspection: Bool { self == .inspect || self == .inspectClips || self == .listen || self == .checkingCaptions }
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
    let spans: [AgentTimelineWork.Span]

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
            spans = work.spans
        }
        guard duration.isFinite, duration > 0, !spans.isEmpty else { return nil }
    }
}

/// Retain only the latest read during a burst. An edit takes priority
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
        if current == cue {
            if !work.isActive { expires = now + cue.kind.acknowledgment }
            return
        }
        if let current, now < holdUntil, current.revision == cue.revision,
           !cue.kind.isCommit, !cue.kind.isSelection {
            pending = cue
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
        // Allow a read to reach its target before the next read takes over.
        // A real edit still interrupts immediately.
        holdUntil = now + (cue.kind.isCommit ? 0.62 : cue.kind.isInspection ? 0.42 : cue.kind.isSelection ? 0.38 : 0.15)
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
        let lane = track(for: cue)
        let scale = documentWidth / CGFloat(duration)
        var rects: [CGRect] = []
        var nearest: (distance: CGFloat, edge: Projection.Edge)?
        var focus: CGRect?
        var best = CGFloat.infinity
        for span in cue.spans {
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
            let a = max(0, left), b = min(width, right)
            let rect = CGRect(x: a, y: lane.lowerBound, width: max(0, b - a), height: lane.upperBound - lane.lowerBound)
            // A batch often contains hundreds of cuts. Keep a single pointer
            // near the centre of the visible part and mark all affected ranges.
            let distance = abs(rect.midX - width / 2)
            if distance < best { best = distance; focus = rect }
            // Merge only marks closer than a display point at this zoom.
            if let last = rects.last, rect.minX <= last.maxX + 0.75 {
                let end = max(last.maxX, rect.maxX)
                rects[rects.count - 1].size.width = end - last.minX
            } else {
                rects.append(rect)
            }
        }
        let y = cue.kind.isCaption || cue.kind.isClip
            ? lane.upperBound - 1
            : lane.lowerBound + (lane.upperBound - lane.lowerBound) * 0.36
        guard let focus else {
            guard let nearest else { return nil }
            let x: CGFloat = if case .left = nearest.edge { 0 } else { width }
            return Projection(rects: [], tip: CGPoint(x: x, y: y), edge: nearest.edge)
        }
        let drag = cue.kind.isSelection && focus.width > 16 && focus.width < width * 0.75
        if cue.kind == .inspect, rects.count > 1,
           let first = rects.first?.midX, let last = rects.last?.midX, last - first > 32 {
            let middle = rects[rects.count / 2].midX
            let stops = middle - first > 32 && last - middle > 32 ? [first, middle, last] : [first, last]
            return Projection(rects: rects, tip: CGPoint(x: last, y: y), reviewStops: stops)
        }
        let x = drag ? focus.maxX : focus.minX
        return Projection(rects: rects, tip: CGPoint(x: x, y: y), dragFrom: drag ? focus.minX : nil)
    }

    func row(_ target: EditorSelection) -> ClosedRange<CGFloat>? {
        if case .primarySegment = target { return (primaryTop + EditorTimelineClipGeometry.pictureInset)...(primaryTop + primaryHeight - EditorTimelineClipGeometry.pictureInset) }
        for track in tracks {
            if let range = track.range(for: target) { return range }
        }
        return nil
    }

    private func track(for cue: AgentTimelineCue) -> ClosedRange<CGFloat> {
        let kind = cue.kind
        let underRuler = (ruler - 3)...ruler
        if kind.isClip {
            // Several placements can share a source. Highlight each on the
            // correct row, or the common ruler when they span different rows.
            guard let first = cue.targets.first, let common = row(first),
                  cue.targets.dropFirst().allSatisfy({ row($0) == common }) else { return underRuler }
            return common
        }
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
                     waveformOnly: usesWaveformClips, tracks: tracks)
    }
}
