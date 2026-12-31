import CoreMedia
import Foundation
import RecorderCore

enum CaptureStreamTimingPolicy {
    static func target(_ rawValue: Int) -> OutputFrameRate {
        rawValue == OutputFrameRate.fps30.rawValue ? .fps30 : .captureEncodingQualityTarget
    }

    static func hevcQuality(source: CaptureSource, compactWindow: Bool) -> Float {
        source == .window && compactWindow ? 0.76 : 0.90
    }

    static func minimumFrameInterval(for source: CaptureSource, targetFrameRate: OutputFrameRate) -> CMTime {
        guard source.capturesDesktop else { return .zero }
        return CMTime(value: 1, timescale: CMTimeScale(target(targetFrameRate.rawValue).rawValue))
    }
}

enum CaptureStreamSurfacePolicy {
    static let queueDepth = 8
}

enum RecordingPerformanceActivityPolicy {
    static let options: ProcessInfo.ActivityOptions = [
        .userInitiated,
        .latencyCritical,
        .idleSystemSleepDisabled,
    ]
}
