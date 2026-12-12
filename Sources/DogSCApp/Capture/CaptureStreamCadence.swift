import CoreMedia
import Foundation
import RecorderCore

/// Choose the source cadence before building the stream. Never discard or
/// synthesize callbacks: screen capture remains VFR with original timestamps.
enum CaptureStreamTimingPolicy {
    static func target(_ rawValue: Int) -> OutputFrameRate {
        rawValue == OutputFrameRate.fps30.rawValue ? .fps30 : .captureEncodingQualityTarget
    }

    // Only the independent window HEVC path owns the encoder settings.
    // Leave native full-display/region recording on ScreenCaptureKit.
    static func hevcQuality(source: CaptureSource, compactWindow: Bool) -> Float {
        source == .window && compactWindow ? 0.76 : 0.90
    }

    static func minimumFrameInterval(for source: CaptureSource, targetFrameRate: OutputFrameRate) -> CMTime {
        guard source.capturesDesktop else { return .zero }
        return CMTime(value: 1, timescale: CMTimeScale(target(targetFrameRate.rawValue).rawValue))
    }
}

/// REC-001/REC-004: keep the maximum ScreenCaptureKit surface pool that Apple
/// exposes for desktop capture. Three additional 4K NV12 surfaces cost roughly
/// 42 MiB, but let WindowServer continue presenting while the hardware encoder
/// briefly owns older surfaces. The eight-surface boundary is declared and
/// verified locally from the ScreenCaptureKit contract.
enum CaptureStreamSurfacePolicy {
    static let queueDepth = 8
}

/// Recording is a foreground, deadline-sensitive user operation. The activity
/// scope ends with the capture run and never remains active in the editor.
enum RecordingPerformanceActivityPolicy {
    static let options: ProcessInfo.ActivityOptions = [
        .userInitiated,
        .latencyCritical,
        .idleSystemSleepDisabled,
    ]
}
