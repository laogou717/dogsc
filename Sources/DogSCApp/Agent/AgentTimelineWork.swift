import Foundation
import Observation
import RecorderCore

/// Ephemeral bridge events in output seconds. Spans belong to the input
/// timeline of this call. A completed ripple edit invalidates those positions.
struct AgentTimelineWork: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
    }
    enum Phase: Equatable, Sendable {
        case started, resolved, succeeded, failed, cancelled
    }

    /// Only tools with a trustworthy position on the program clock appear
    /// on the timeline. Previews and committed edits have different meanings.
    enum Action: Sendable {
        case prepare, listen, inspect, preview, cutting, join, captions, checkingCaptions, correction
        case inspectClips, placement, update, removal

        init?(_ method: String, completed: Bool = false) {
            switch method {
            case "audio.prepare" where !completed: self = .prepare
            case "audio.transcribe", "audio.analyzeEdits": self = .listen
            case "canvas.review", "canvas.snapshot": self = .inspect
            case "audio.previewCuts": self = .preview
            case "timeline.cut": self = completed ? .join : .cutting
            case "subtitles.set", "subtitles.fromWords": self = .captions
            case "subtitles.alignToSpeech": self = completed ? .correction : .checkingCaptions
            case "subtitles.updateText": self = .correction
            case "timeline.addAudio", "timeline.addVideo", "timeline.addSticker", "timeline.insertBlack",
                 "html.create", "sound.create", "zoom.add", "motion3d.add", "highlight.add": self = .placement
            case "timeline.inspect": self = .inspectClips
            case "timeline.update", "html.update": self = .update
            case "timeline.remove": self = .removal
            default: return nil
            }
        }
    }
    let turn: UUID
    let call: UUID
    let method: String
    let duration: Double
    var phase: Phase
    var spans: [Span]
    var revision: UInt64 = 0
    /// One target per span in output order. Removed clips have no visible target.
    var targets: [EditorSelection] = []

    /// Committed positions use the new output clock. Keep the original
    /// ranges for chat history even when the main track has rippled.
    struct Commit: Equatable, Sendable {
        let revision: UInt64
        let duration: Double
        let spans: [Span]
    }
    var commit: Commit?

    var isActive: Bool { phase == .started || phase == .resolved }
    var isPreview: Bool { method == "audio.previewCuts" }

    @MainActor
    var detail: String? {
        guard let first = spans.first else { return nil }
        func clock(_ seconds: Double) -> String {
            let hundredths = Int((seconds * 100).rounded())
            let whole = AgentBridgeServer.clock(Double(hundredths / 100))
            return hundredths % 100 == 0 ? whole : whole + String(format: ".%02d", hundredths % 100)
        }
        if spans.count == 1 {
            return first.start == first.end ? clock(first.start) : clock(first.start) + "–" + clock(first.end)
        }
        return String(format: appLocalized("%lld 处 · %@–%@"), Int64(spans.count),
                      clock(first.start), clock(spans.map(\.end).max() ?? first.end))
    }

    /// Historical ranges describe the program when the call began. In
    /// particular, a ripple cut changes their meaning, so never use these as
    /// seek targets after the call.
    @MainActor
    var historyDetail: String? {
        guard let detail else { return nil }
        return method == "timeline.cut" ? String(format: appLocalized("剪辑前 %@"), detail) : detail
    }
}

@MainActor
protocol AgentTimelineFeedback: AnyObject {
    var isHighlighting: Bool { get }
    func receive(_ work: AgentTimelineWork)
    func clearFeedback()
}

/// Keep independent calls separate even when CLI tool requests overlap.
/// Only the bridge supplies positions. No operation in here seeks the player.
@MainActor @Observable
final class AgentTimelineActivity {
    /// The overview is independent of the transient pointer. Recent *successful*
    /// reads stay visible while the assistant waits, including off-screen reads.
    struct Overview: Equatable {
        let revision: UInt64
        let duration: Double
        var survey: UUID?
        var spans: [AgentTimelineWork.Span] = []

        func matches(revision: UInt64, duration: Double) -> Bool {
            self.revision == revision && abs(self.duration - duration) < 0.001
        }
    }
    private(set) var overview: Overview?

    func surveyed(call: UUID, revision: UInt64, duration: Double) {
        guard duration.isFinite, duration > 0 else { return }
        var next = Overview(revision: revision, duration: duration, survey: call)
        if let overview {
            guard revision >= overview.revision else { return }
            if overview.matches(revision: revision, duration: duration) { next.spans = overview.spans }
        }
        overview = next
    }

    private func remember(_ work: AgentTimelineWork) {
        guard work.phase == .succeeded else { return }
        if work.commit != nil { overview = nil; return }
        guard work.method == "canvas.review" || work.method == "canvas.snapshot" || work.method == "timeline.inspect",
              !work.spans.isEmpty, work.duration > 0 else { return }
        var next = Overview(revision: work.revision, duration: work.duration)
        if let overview {
            guard overview.revision <= work.revision else { return }
            if overview.matches(revision: work.revision, duration: work.duration) { next = overview }
        }
        for span in work.spans.suffix(36) {
            next.spans.removeAll { $0 == span }
            next.spans.append(span)
        }
        next.spans = Array(next.spans.suffix(36))
        overview = next
    }

    // Only the isolated overlay needs a layout snapshot, and only while
    // there is something to show. Tool chatter never invalidates the tracks.
    private(set) var needsLayout = false
    @ObservationIgnored private(set) var active: [AgentTimelineWork] = []
    @ObservationIgnored var onEvent: ((AgentTimelineWork) -> Void)?
    @ObservationIgnored weak var feedback: (any AgentTimelineFeedback)?

    func releaseLayoutIfIdle() {
        if needsLayout, active.isEmpty, feedback?.isHighlighting != true { needsLayout = false }
    }

    private func publish(_ work: AgentTimelineWork) {
        onEvent?(work)
        feedback?.receive(work)
    }

    func begin(turn: UUID, call: UUID, method: String, duration: @autoclosure () -> Double, revision: UInt64 = 0) {
        guard AgentTimelineWork.Action(method) != nil else { return }
        let work = AgentTimelineWork(turn: turn, call: call, method: method,
                                     duration: duration(), phase: .started, spans: [], revision: revision)
        if !needsLayout { needsLayout = true }
        active.append(work)
        publish(work)
    }

    func resolve(_ spans: [AgentTimelineWork.Span], call: UUID? = AgentOperationLog.callID) {
        guard let call, let index = active.firstIndex(where: { $0.call == call }) else { return }
        let duration = active[index].duration
        guard spans.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 &&
            $0.start <= $0.end && $0.end <= duration + 0.001 }) else { return }
        active[index].spans = spans.sorted { $0.start < $1.start }
        active[index].phase = .resolved
        publish(active[index])
    }

    func committed(revision: UInt64, call: UUID? = AgentOperationLog.callID) {
        guard let call, let index = active.firstIndex(where: { $0.call == call }) else { return }
        let work = active[index]
        guard work.revision != revision, !work.spans.isEmpty else { return }
        active[index].commit = .init(revision: revision, duration: work.duration, spans: work.spans)
    }

    /// Look up the actual objects after validation. Reads must still be on
    /// their original revision, writes must have changed it. For a deletion
    /// use the previous clips, then move their times past any ripple.
    func locateClips(_ ids: Set<UUID>, in store: EditorStore, durations: [UUID: TimeInterval],
                     removedFrom previous: ProjectTimeline? = nil, call: UUID? = AgentOperationLog.callID) {
        guard let call, !ids.isEmpty, let index = active.firstIndex(where: { $0.call == call }) else { return }
        let reading = active[index].method == "timeline.inspect"
        guard reading == (active[index].revision == store.timelineRevision) else { return }
        let result = store.project.timeline
        let t = previous ?? result
        var spans: [AgentTimelineWork.Span] = []
        var targets: [EditorSelection] = []
        func add(_ selection: EditorSelection, _ start: Double, _ end: Double) {
            spans.append(.init(start: start, end: end))
            if previous == nil { targets.append(selection) }
        }
        for c in t.zoomClips where ids.contains(c.id) { add(.zoom(c.id), c.startTime, c.endTime) }
        for c in t.screenMotionClips where ids.contains(c.id) { add(.screenMotion(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.cameraMotionClips where ids.contains(c.id) { add(.cameraMotion(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.screenEffectClips where ids.contains(c.id) { add(.screenEffect(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.mosaicClips where ids.contains(c.id) { add(.mosaic(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.videoClips where ids.contains(c.id) { add(.videoClip(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.stickerClips where ids.contains(c.id) { add(.sticker(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.animationClips where ids.contains(c.id) { add(.animation(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.audioClips where ids.contains(c.id) { add(.audioClip(c.id), c.timing.startTime, c.timing.endTime) }
        for c in t.subtitleCues where ids.contains(c.id) { add(.subtitle(c.id), c.timing.startTime, c.timing.endTime) }
        var duration = active[index].duration
        if spans.count < ids.count {
            guard let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: durations) else { return }
            let primary = map.segments.filter { ids.contains($0.id) }
            if previous != nil {
                guard let after = try? TimelineMap(sourceSequence: result.sourceSequence, sourceDurations: durations) else { return }
                duration = after.outputDuration
                func shifted(_ time: Double) -> Double {
                    let removed = primary.reduce(0.0) { $0 + min($1.outputDuration, max(0, time - $1.outputStart)) }
                    return min(duration, max(0, time - removed))
                }
                spans = spans.map { .init(start: shifted($0.start), end: shifted($0.end)) }
                var shift = 0.0
                for segment in primary {
                    let seam = min(duration, max(0, segment.outputStart - shift))
                    add(.primarySegment(segment.id), seam, seam)
                    shift += segment.outputDuration
                }
            } else {
                duration = map.outputDuration
                for segment in primary { add(.primarySegment(segment.id), segment.outputStart, segment.outputEnd) }
            }
        }
        guard spans.count == ids.count, duration.isFinite, duration > 0,
              spans.allSatisfy({ $0.start >= 0 && $0.end >= $0.start && $0.end <= duration + 0.001 }) else { return }
        // Traversal is by kind, not by time. Keep each ID attached to its
        // interval when interleaving tracks or repeated asset placements.
        let order = spans.indices.sorted { spans[$0].start < spans[$1].start }
        let ordered = order.map { spans[$0] }
        active[index].targets = targets.isEmpty ? [] : order.map { targets[$0] }
        if reading {
            resolve(ordered, call: call)
        } else {
            active[index].commit = .init(revision: store.timelineRevision, duration: duration, spans: ordered)
        }
    }

    /// Use the actual removed segments. A requested range may have been
    /// rounded to a split boundary, merged with another or not cut at all.
    func committedCuts(_ removed: [(Double, Double)], duration: Double, revision: UInt64,
                       call: UUID? = AgentOperationLog.callID) {
        guard let call, let index = active.firstIndex(where: { $0.call == call }),
              duration.isFinite, duration > 0, !removed.isEmpty else { return }
        var shift = 0.0
        var joins: [AgentTimelineWork.Span] = []
        for (start, end) in removed.sorted(by: { $0.0 < $1.0 }) {
            guard start.isFinite, end.isFinite, end > start else { return }
            let seam = min(max(start - shift, 0), duration)
            joins.append(.init(start: seam, end: seam))
            shift += end - start
        }
        active[index].commit = .init(revision: revision, duration: duration, spans: joins)
    }

    func finish(_ call: UUID, phase: AgentTimelineWork.Phase) {
        guard let index = active.firstIndex(where: { $0.call == call }) else { return }
        var work = active.remove(at: index)
        work.phase = phase
        if phase != .succeeded { work.commit = nil }
        remember(work)
        publish(work)
        releaseLayoutIfIdle()
    }

    func cancelAll(clearFeedback: Bool = true) {
        for work in active { finish(work.call, phase: .cancelled) }
        overview = nil
        if clearFeedback { feedback?.clearFeedback() }
        releaseLayoutIfIdle()
    }
}
