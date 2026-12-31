import AVFoundation
import Foundation

/// Native output-clock volume events. Playback never owns a processing tap
/// or infers segment positions from decoder callback timestamps.
enum TimelineAudioEnvelope {
    struct Span {
        let range: CMTimeRange
        let gain: Float
    }

    static func parameters(
        track: AVCompositionTrack,
        defaultGain: Float,
        spans: [Span]
    ) -> AVMutableAudioMixInputParameters {
        let input = AVMutableAudioMixInputParameters(track: track)
        func level(_ gain: Float) -> Float { min(max(gain.isFinite ? gain : 0, 0), 1) }
        // A change exactly at the cut can bleed into the samples on either
        // side. The composition reserves an empty interval on this lane for
        // each change. Use the entire gap, with no ramp on the audio itself.
        var previous: Span?
        for span in spans where span.range.start.isNumeric && span.range.end.isNumeric && span.range.duration > .zero {
            let gain = level(span.gain)
            if let last = previous {
                if last.gain != gain {
                    if last.range.end < span.range.start {
                        input.setVolumeRamp(fromStartVolume: last.gain, toEndVolume: gain,
                            timeRange: CMTimeRange(start: last.range.end, end: span.range.start))
                    } else {
                        input.setVolume(gain, at: span.range.start)
                    }
                }
            } else {
                input.setVolume(gain, at: .zero)
            }
            previous = Span(range: span.range, gain: gain)
        }
        if previous == nil { input.setVolume(level(defaultGain), at: .zero) }
        return input
    }
}
