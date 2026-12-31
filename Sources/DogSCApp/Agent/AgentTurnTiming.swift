import Foundation

/// Times a single assistant turn using a monotonic clock. Bridge calls may
/// overlap. The remaining wall time includes CLI work, transport and user/model
/// waits and cannot be attributed to model inference alone.
struct AgentTurnTiming {
    let start: TimeInterval
    private var dispatched: TimeInterval?
    private var firstResponse: TimeInterval?
    private var firstTool: TimeInterval?
    private var firstEdit: TimeInterval?
    private var openTools: Set<UUID> = []
    private var busySince: TimeInterval?
    private var busy: TimeInterval = 0
    private var count = 0
    private var peak = 0
    private var inputBytes = 0
    private var reusedSession = false
    var preparedAnalysisID: String?
    var speechPreparationClaimed = false

    init(start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.start = start
    }

    mutating func dispatch(inputBytes: Int, reused: Bool = false, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        dispatched = now
        self.inputBytes = inputBytes
        reusedSession = reused
    }

    mutating func received(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if firstResponse == nil { firstResponse = now }
    }

    mutating func begin(_ id: UUID, at now: TimeInterval) {
        guard openTools.insert(id).inserted else { return }
        if firstTool == nil { firstTool = now }
        if busySince == nil { busySince = now }
        count += 1
        peak = max(peak, openTools.count)
    }

    mutating func end(_ id: UUID, hasEdits: Bool, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard openTools.remove(id) != nil else { return }
        if hasEdits, firstEdit == nil { firstEdit = now }
        if openTools.isEmpty, let since = busySince {
            busy += now - since
            busySince = nil
        }
    }

    func summary(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String: Any] {
        let elapsed = now - start
        let occupied = busy + (busySince.map { now - $0 } ?? 0)
        func ms(_ value: TimeInterval) -> Int { Int((max(0, value) * 1000).rounded()) }
        var result: [String: Any] = [
            "totalMS": ms(elapsed), "bridgeBusyMS": ms(occupied), "outsideBridgeMS": ms(elapsed - occupied),
            "toolCount": count, "peakConcurrentTools": peak, "promptBytes": inputBytes,
            "reusedCLIProcess": reusedSession, "usedShortcutPreparation": speechPreparationClaimed
        ]
        if let dispatched {
            result["dispatchMS"] = ms(dispatched - start)
            if let firstResponse { result["firstCLIEventAfterDispatchMS"] = ms(firstResponse - dispatched) }
        }
        if let firstTool { result["firstToolMS"] = ms(firstTool - start) }
        if let firstEdit { result["firstObservedEditMS"] = ms(firstEdit - start) }
        return result
    }
}
