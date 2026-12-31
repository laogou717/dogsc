import AVFoundation
import Foundation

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
        let fallback = min(max(defaultGain.isFinite ? defaultGain : 0, 0), 1)
        let valid = spans.filter { $0.range.start.isNumeric && $0.range.end.isNumeric && $0.range.duration > .zero }
            .sorted { $0.range.start < $1.range.start }
        var ordered: [Span] = []
        for span in valid {
            if let last = ordered.last, last.gain == span.gain, last.range.end == span.range.start {
                ordered[ordered.count - 1] = Span(range: CMTimeRange(start: last.range.start, end: span.range.end), gain: span.gain)
            } else { ordered.append(span) }
        }
        guard !ordered.isEmpty else {
            input.setVolume(fallback, at: .zero)
            return input
        }
        var previousEnd = CMTime.zero
        for span in ordered {
            let gain = min(max(span.gain.isFinite ? span.gain : 0, 0), 1)
            let start = span.range.start
            let end = span.range.end
            if start > previousEnd {
                input.setVolumeRamp(fromStartVolume: fallback, toEndVolume: fallback,
                    timeRange: CMTimeRange(start: previousEnd, end: start))
            }
            input.setVolumeRamp(fromStartVolume: gain, toEndVolume: gain,
                timeRange: span.range)
            previousEnd = end
        }
        return input
    }

}
