import AVFoundation

extension AVPlayer {
    // A seek or a duration lookup may finish before a local movie can start.
    // setRate(time:atHostTime:) throws an ObjC exception in that interval.
    nonisolated var readyForHostClock: Bool {
        status == .readyToPlay && currentItem?.status == .readyToPlay
            && !automaticallyWaitsToMinimizeStalling
    }

    @discardableResult
    nonisolated func playAligned(_ speed: Float, time: CMTime, host: CMTime) -> Bool {
        guard readyForHostClock, speed.isFinite, time.isNumeric, time >= .zero, host.isNumeric else { return false }
        setRate(speed, time: time, atHostTime: host)
        return true
    }
}
