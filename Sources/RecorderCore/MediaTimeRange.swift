import Foundation

public struct MediaTimeRange: Equatable, Sendable {
    public let start: TimeInterval
    public let duration: TimeInterval

    public init?(start: TimeInterval, duration: TimeInterval) {
        let end = start + duration
        guard start.isFinite,
              duration.isFinite,
              duration > 0,
              end.isFinite else { return nil }
        self.start = start
        self.duration = duration
    }

    public var end: TimeInterval {
        start + duration
    }

}
