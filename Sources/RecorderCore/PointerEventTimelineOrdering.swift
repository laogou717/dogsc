import Foundation

public enum PointerEventTimelineOrdering {
    public static func isNormalized(_ events: [PointerEventRecord]) -> Bool {
        var previousTime: TimeInterval?
        for event in events {
            guard event.time.isFinite else { return false }
            if let previousTime, event.time < previousTime { return false }
            previousTime = event.time
        }
        return true
    }

    public static func normalized(_ events: [PointerEventRecord]) -> [PointerEventRecord] {
        guard !isNormalized(events) else {
            return events
        }
        var repaired = events.filter { $0.time.isFinite }
        repaired.sort { $0.time < $1.time }
        return repaired
    }
}
