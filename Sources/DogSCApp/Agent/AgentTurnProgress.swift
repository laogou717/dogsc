import Foundation
import Observation

/// One source for the assistant row and the compact timeline control. Only
/// visible status changes invalidate them; clock ticks are local to the views.
@MainActor @Observable
final class AgentTurnProgress {
    typealias Activity = AgentChatModel.Activity
    private(set) var activity: Activity?
    private(set) var startedAt: Date?
    private(set) var lastResult: String?
    private(set) var lastStepSucceeded = true
    private(set) var publicSummary = ""
    @ObservationIgnored private var lastEventAt: Date?
    struct Operation: Identifiable, Equatable {
        let id: UUID
        let startedAt = Date()
        var activity: Activity
    }
    private(set) var calls: [Operation] = []
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var reviewedFrames = 0
    @ObservationIgnored private var reviewRange: ClosedRange<Double>?
    private var settlingTool: Activity?
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    func start(at date: Date = Date()) {
        reset()
        startedAt = date
        update(.thinking, at: date)
    }

    func reset() {
        clearSettlingTool()
        calls = []
        stopping = false
        lastResult = nil
        lastStepSucceeded = true
        lastEventAt = nil
        publicSummary = ""
        reviewedFrames = 0
        reviewRange = nil
        activity = nil
        startedAt = nil
    }

    func stop(_ title: String) {
        clearSettlingTool()
        stopping = true
        calls = []
        activity = Activity(kind: .thinking, title: title)
    }

    /// A provider can stream while several bridge operations overlap. Keep
    /// the most recent live operation above the provider's generic activity.
    func update(_ next: Activity, at date: Date = Date()) {
        guard startedAt != nil, !stopping else { return }
        lastEventAt = date
        guard calls.isEmpty else { return }
        if !next.summary.isEmpty, next.kind == .thinking { publicSummary = next.summary }
        present(next)
    }

    func begin(_ call: UUID, method: String, detail: String? = nil) {
        guard startedAt != nil, !stopping else { return }
        let next = Activity(kind: .tool, title: AgentChatModel.toolTitle(method), detail: detail)
        if let index = calls.firstIndex(where: { $0.id == call }) {
            if detail != nil { calls[index].activity.detail = detail }
        } else {
            calls.append(Operation(id: call, activity: next))
        }
        showCurrent()
    }

    func replace(_ call: UUID, method: String, detail: String? = nil) {
        guard let index = calls.firstIndex(where: { $0.id == call }) else { return }
        calls[index].activity = Activity(kind: .tool, title: AgentChatModel.toolTitle(method), detail: detail)
        showCurrent()
    }

    func measured(_ call: UUID, completed: Int, total: Int) {
        guard total > 0, (0...total).contains(completed),
              let index = calls.firstIndex(where: { $0.id == call }) else { return }
        calls[index].activity.progress = Double(completed) / Double(total)
        calls[index].activity.units = "\(completed) / \(total)"
        showCurrent()
    }

    func end(_ call: UUID) {
        guard let index = calls.firstIndex(where: { $0.id == call }) else { return }
        calls.remove(at: index)
        showCurrent()
    }

    private func showCurrent() {
        lastEventAt = Date()
        present(calls.last?.activity ?? .thinking)
    }

    // The provider and the bridge can both announce a tool before the range
    // is known. Coalesce their short gaps without extending the hold on
    // duplicates. Only the presentation is delayed, never a call or receipt.
    private func present(_ next: Activity) {
        if next.kind == .thinking, next.title == Activity.thinking.title {
            if let activity, activity.kind == .tool, lastStepSucceeded, settlingTool == nil {
                settlingTool = activity
                settleTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    self?.settlingTool = nil
                    self?.settleTask = nil
                }
            }
        } else if next.kind != .tool || next.title != settlingTool?.title || next.detail != nil || next.progress != nil {
            clearSettlingTool()
        }
        if activity != next { activity = next }
    }

    private func clearSettlingTool() {
        guard settlingTool != nil else { return }
        settleTask?.cancel()
        settleTask = nil
        settlingTool = nil
    }

    func displayTitle(at date: Date) -> String {
        settlingTool?.title ?? title(at: date)
    }

    var displayDetail: String? {
        activity?.detail ?? settlingTool?.detail
    }

    var showsStatusLine: Bool {
        activity?.kind == .tool || settlingTool != nil || lastResult != nil || displayDetail != nil
    }

    /// Accumulate only adjacent successful sheet reads, using decoded frame
    /// counts, not the number requested. All individual calls remain in history.
    func record(_ step: AgentChatModel.Step, at date: Date = Date()) {
        guard startedAt != nil, !stopping else { return }
        lastEventAt = date
        publicSummary = ""
        lastStepSucceeded = step.done
        if !step.done { clearSettlingTool() }
        if step.done, step.method == "canvas.review", let count = step.frameCount, count > 0,
           let first = step.firstFrame, let last = step.lastFrame, first.isFinite, last.isFinite, first <= last {
            reviewedFrames += count
            let start = min(reviewRange?.lowerBound ?? first, first)
            let end = max(reviewRange?.upperBound ?? last, last)
            reviewRange = start...end
            let title = String(format: appLocalized("已对照 %lld 帧原片"), Int64(reviewedFrames))
            lastResult = title + " · " + AgentBridgeServer.clock(start) + "–" + AgentBridgeServer.clock(end)
        } else {
            reviewedFrames = 0
            reviewRange = nil
            lastResult = [step.title, step.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    func receivedMessage() {
        guard !stopping else { return }
        reviewedFrames = 0
        reviewRange = nil
        publicSummary = ""
        lastResult = nil
        update(.thinking)
        clearSettlingTool()
    }

    /// No speculative phases or invented percentages. Silence from the model
    /// is distinct from a long local tool invocation with no intermediate data.
    func title(at date: Date) -> String {
        guard let activity else { return appLocalized("AI 剪辑") }
        guard !stopping, activity.kind == .thinking else { return activity.title }
        if let lastEventAt, date.timeIntervalSince(lastEventAt) >= 15 {
            return appLocalized("等待 AI 响应")
        }
        return activity.title
    }

    func idleTime(at date: Date) -> TimeInterval? {
        guard !stopping, let lastEventAt else { return nil }
        let interval = date.timeIntervalSince(lastEventAt)
        return interval >= 15 ? interval : nil
    }

    /// Only an explicit, user-facing summary may be shown here. Provider
    /// reasoning payloads and private deltas never enter the transcript.
    nonisolated static func summary(_ item: [String: Any]) -> String {
        guard let parts = item["summary"] as? [[String: Any]] else { return "" }
        let text = parts.compactMap { part -> String? in
            guard part["type"] as? String == "summary_text" else { return nil }
            return part["text"] as? String
        }.joined(separator: "\n")
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))
    }
}
