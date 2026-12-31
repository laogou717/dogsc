import Foundation
import Observation

@MainActor @Observable
final class AgentTurnProgress {
    typealias Activity = AgentChatModel.Activity
    private(set) var activity: Activity?
    private(set) var startedAt: Date?
    private(set) var lastResult: String?
    private(set) var lastStepSucceeded = true
    private(set) var publicSummary = ""
    @ObservationIgnored private var lastEventAt: Date?
    @ObservationIgnored private var calls: [(id: UUID, activity: Activity)] = []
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
            calls.append((call, next))
        }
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

    nonisolated static func summary(_ item: [String: Any]) -> String {
        guard let parts = item["summary"] as? [[String: Any]] else { return "" }
        let text = parts.compactMap { part -> String? in
            guard part["type"] as? String == "summary_text" else { return nil }
            return part["text"] as? String
        }.joined(separator: "\n")
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))
    }
}
