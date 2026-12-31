import Foundation
import Observation
import RecorderCore

struct AgentTimelineWork: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
    }
    enum Phase: Equatable, Sendable {
        case started, resolved, succeeded, failed, cancelled
    }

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
            case "subtitles.set", "subtitles.fromWords": self = completed ? .captions : .checkingCaptions
            case "subtitles.alignToSpeech": self = completed ? .correction : .checkingCaptions
            case "subtitles.updateText": self = completed ? .correction : .checkingCaptions
            case "timeline.addAudio", "timeline.addVideo", "timeline.addSticker", "timeline.insertBlack",
                 "html.create", "sound.create", "zoom.add", "motion3d.add", "highlight.add": self = .placement
            case "timeline.inspect": self = .inspectClips
            case "timeline.update", "html.update": self = completed ? .update : .inspectClips
            case "timeline.remove": self = completed ? .removal : .inspectClips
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
    var targets: [EditorSelection] = []
    var processedCuts: Int?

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

    @MainActor
    var historyDetail: String? {
        guard let detail else { return nil }
        return method == "timeline.cut" ? String(format: appLocalized("剪辑前 %@"), detail) : detail
    }
}

@MainActor
protocol AgentTimelineFeedback: AnyObject {
    var isHighlighting: Bool { get }
    var showsLiveCuts: Bool { get }
    func receive(_ work: AgentTimelineWork)
    func clearFeedback()
}

extension AgentTimelineFeedback {
    var showsLiveCuts: Bool { false }
}

@MainActor @Observable
final class AgentTimelineActivity {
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
        guard ["canvas.review", "canvas.snapshot", "timeline.inspect", "audio.analyzeEdits",
               "audio.transcribe", "audio.previewCuts"].contains(work.method),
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

    private(set) var needsLayout = false
    @ObservationIgnored private(set) var active: [AgentTimelineWork] = []
    @ObservationIgnored var onEvent: ((AgentTimelineWork) -> Void)?
    @ObservationIgnored weak var feedback: (any AgentTimelineFeedback)?

    func releaseLayoutIfIdle() {
        if needsLayout, active.isEmpty, feedback?.isHighlighting != true { needsLayout = false }
    }

    private func publish(_ work: AgentTimelineWork) {
        onEvent?(work)
        if work.isActive, !active.contains(where: { $0.call == work.call }) { return }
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
        let sorted = spans.sorted { $0.start < $1.start }
        if active[index].phase == .resolved && active[index].spans == sorted { return }
        active[index].spans = sorted
        if active[index].method == "timeline.cut", sorted.count > 1, feedback?.showsLiveCuts == true {
            active[index].processedCuts = 0
        }
        active[index].phase = .resolved
        publish(active[index])
    }

    func streamCuts(_ receipts: AsyncStream<Int>, call: UUID, total: Int,
                    progress: AgentTurnProgress?) async throws {
        let start = ContinuousClock.now
        let budget = min(0.56, 0.085 * Double(total))
        for await completed in receipts {
            try Task.checkCancellation()
            guard let index = active.firstIndex(where: { $0.call == call }),
                  active[index].spans.count == total else { return }
            progress?.measured(call, completed: completed, total: total)
            guard active[index].processedCuts != nil, feedback?.showsLiveCuts == true else { continue }
            active[index].processedCuts = completed
            publish(active[index])
            let deadline = start.advanced(by: .seconds(budget * Double(completed) / Double(total)))
            if deadline > .now { try await Task.sleep(until: deadline, clock: .continuous) }
        }
    }

    func committed(revision: UInt64, call: UUID? = AgentOperationLog.callID) {
        guard let call, let index = active.firstIndex(where: { $0.call == call }) else { return }
        let work = active[index]
        guard work.revision != revision, !work.spans.isEmpty else { return }
        active[index].commit = .init(revision: revision, duration: work.duration, spans: work.spans)
    }

    func locateClips(_ ids: Set<UUID>, in store: EditorStore, durations: [UUID: TimeInterval],
                     inspecting: Bool = false, removedFrom previous: ProjectTimeline? = nil,
                     call: UUID? = AgentOperationLog.callID) {
        guard let call, !ids.isEmpty, let index = active.firstIndex(where: { $0.call == call }) else { return }
        let reading = inspecting || active[index].method == "timeline.inspect"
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
        let order = spans.indices.sorted { spans[$0].start < spans[$1].start }
        let ordered = order.map { spans[$0] }
        active[index].targets = targets.isEmpty ? [] : order.map { targets[$0] }
        if reading {
            resolve(ordered, call: call)
        } else {
            active[index].commit = .init(revision: store.timelineRevision, duration: duration, spans: ordered)
        }
    }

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
