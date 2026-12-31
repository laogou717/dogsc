import AVFoundation
import RecorderCore

/// A camera can start with host timestamps at ~29.97 fps, then stamp every
/// frame on a 30 Hz grid while the device still delivers ~29.97 fps. A short
/// file alone is not evidence: the camera could simply have stopped early.
enum CameraClockAnalysis {
    static func transition(camera: LoadedTimelineTrack?, reference: ProjectMediaReference?) throws -> TimeInterval? {
        // Source tracks survive an editor sync-point edit. Measure independently
        // of the initial anchors so deleting the last legacy point can restore
        // the clock immediately, just as reopening the file would.
        guard let camera, let reference, let stop = reference.sourceEndTime,
              reference.sourceTimeScale == nil else { return nil }
        let end = camera.timeRange.end.seconds
        let missing = stop - end
        // Most takes exit before opening the sample index. No pixel decode.
        guard missing >= 0.20, missing <= min(10, camera.timeRange.duration.seconds * 0.0013),
              let cursor = camera.track.makeSampleCursorAtLastSampleInDecodeOrder() else { return nil }
        // Decode order may end on a B frame. Start at the last displayed sample.
        _ = cursor.stepInPresentationOrder(byCount: 64)
        let last = cursor.presentationTimeStamp.seconds
        guard last < end, end - last < 0.1 else { return nil }
        return try transition(last: last, fileEnd: end, stop: stop) {
            guard cursor.stepInPresentationOrder(byCount: -1) == -1 else { return nil }
            return cursor.presentationTimeStamp.seconds
        }
    }

    /// Walk backwards to the first fixed-clock sample. The preceding clock
    /// must independently predict the deficit at the shared capture stop.
    static func transition(last: Double, fileEnd: Double, stop: Double,
                           previous: () -> Double?) throws -> Double? {
        let missing = stop - fileEnd
        var boundary = last
        var count = 0
        while let earlier = previous() {
            if count.isMultiple(of: 1024) { try Task.checkCancellation() }
            let interval = boundary - earlier
            // Allow a dropped frame, but not a recording gap or ordinary VFR.
            guard interval > 0, interval < 0.08 else { return nil }
            if !CameraCaptureClock.isFixedInterval(interval) {
                let tail = fileEnd - boundary
                let drift = missing / tail
                guard tail >= 150, (0.0008...0.0013).contains(drift) else { return nil }
                return confirmsDrift(drift, tail: tail, before: earlier, previous: previous) ? boundary : nil
            }
            boundary = earlier
            count += 1
        }
        return nil
    }

    private static func confirmsDrift(_ drift: Double, tail: Double, before: Double,
                                      previous: () -> Double?) -> Bool {
        // Compare complete ten-second blocks, not individual noisy
        // intervals. A dropped frame invalidates only its own block.
        var start = before
        var rates: [Double] = []
        blocks: for _ in 0..<12 {
            var end = start
            for _ in 0..<300 {
                guard let sample = previous() else { break blocks }
                guard sample < end else { return false }
                end = sample
            }
            rates.append((start - end) / 10 - 1)
            start = end
        }
        guard rates.count >= 6,
              rates.filter({ abs($0 - drift) <= 0.00025 }).count * 4 >= rates.count * 3 else { return false }
        rates.sort()
        let median = (rates[(rates.count - 1) / 2] + rates[rates.count / 2]) / 2
        return abs(median - drift) * tail < 0.10
    }
}
