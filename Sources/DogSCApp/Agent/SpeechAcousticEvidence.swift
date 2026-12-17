import Foundation

/// Energy evidence is independent of recognizer token gaps. It describes
/// measured audio, not sentence completeness or permission to make an edit.
struct SpeechAcousticEvidence: Sendable {
    struct Quiet: Sendable {
        let start: Double
        let end: Double
        let region: Int
        let thresholdDB: Float
    }

    struct PauseGroup: Sendable {
        let start: Double
        var end: Double
        var quietSeconds: Double
        var regions: Set<Int>
        var briefActivitySeconds: Double { max(0, end - start - quietSeconds) }
    }

    let activity: SpeechActivity
    let quiet: [Quiet]
    let pauseGroups: [PauseGroup]

    init(activity: SpeechActivity, regions: [SpeechEditAnalysis.Region]) throws {
        let ranges = regions.enumerated().compactMap { index, region in
            region.audible ? (index, region.speechSourceID, region.start, region.end) : nil
        }
        try self.init(activity: activity, ranges: ranges, forSubtitles: false)
    }

    /// Captions follow the rendered voice mix across edit points. A quiet clip
    /// can contain only room tone, so its own peak is a poor reference for speech.
    init(subtitleActivity activity: SpeechActivity) throws {
        try self.init(activity: activity, ranges: [(0, UUID(), 0, activity.duration)], forSubtitles: true)
    }

    private init(activity: SpeechActivity, ranges: [(Int, UUID, Double, Double)], forSubtitles: Bool) throws {
        self.activity = activity
        var result: [Quiet] = []
        let step = activity.frameDuration
        let minContrast: Float = forSubtitles ? 12 : 10

        // Per-source speech/floor reference keeps multi-second pauses (>6 s)
        // from dropping to -65 dB when a local 6 s window contains only room
        // tone, while still keeping each imported recording's mic gain isolated
        // and refusing to mark room tone as silence in speech-free recordings.
        var rangesBySource: [UUID: [(Int, Int)]] = [:]
        for (_, sourceID, start, end) in ranges {
            let lo = max(0, min(activity.levels.count, Int(ceil(start / step))))
            let hi = max(lo, min(activity.levels.count, Int(floor(end / step))))
            guard hi > lo else { continue }
            rangesBySource[sourceID, default: []].append((lo, hi))
        }
        var sourceReference: [UUID: (floor: Float, peak: Float)] = [:]
        let minVoicedFrames = max(Int(ceil(1.0 / step)), 1)
        for (sourceID, spans) in rangesBySource {
            let totalFrames = spans.reduce(0) { $0 + ($1.1 - $1.0) }
            guard totalFrames > 0 else { continue }
            let strideStep = max(1, totalFrames / 6000)
            var samples: [Float] = []
            samples.reserveCapacity(min(totalFrames, 6500))
            for (lo, hi) in spans {
                var idx = lo
                while idx < hi {
                    samples.append(activity.levels[idx])
                    idx += strideStep
                }
            }
            guard !samples.isEmpty else { continue }
            let sorted = samples.sorted()
            let floor = sorted[Int(Double(sorted.count - 1) * 0.15)]
            let p90 = sorted[Int(Double(sorted.count - 1) * 0.9)]
            if p90 - floor >= minContrast {
                sourceReference[sourceID] = (floor, p90)
            } else if totalFrames >= minVoicedFrames {
                // Sparse speech in a recording dominated by >90% silent waiting:
                // require at least ~1 s of sustained above-floor activity so
                // isolated mouse clicks in a speech-free clip never fake speech.
                var active: [Float] = []
                for (lo, hi) in spans {
                    for idx in lo..<hi where activity.levels[idx] >= floor + minContrast {
                        active.append(activity.levels[idx])
                    }
                }
                if active.count >= minVoicedFrames {
                    active.sort()
                    let activePeak = active[Int(Double(active.count - 1) * 0.75)]
                    sourceReference[sourceID] = (floor, activePeak)
                }
            }
        }

        for (regionID, sourceID, start, end) in ranges {
            try Task.checkCancellation()
            let lo = max(0, min(activity.levels.count, Int(ceil(start / step))))
            let hi = max(lo, min(activity.levels.count, Int(floor(end / step))))
            guard hi > lo else { continue }
            var first: Int?
            var quietThreshold: Float = -65
            var threshold: Float = -65
            let block = max(Int((forSubtitles ? 1 : 2) / step), 1)
            let context = forSubtitles ? Int(2.5 / step) : block
            let ref = sourceReference[sourceID]
            for i in lo..<hi {
                if (i - lo).isMultiple(of: block) {
                    try Task.checkCancellation()
                    let window = activity.levels[max(lo, i - context)..<min(hi, i + block + context)].sorted()
                    let floor = window[Int(Double(window.count - 1) * 0.15)]
                    let peak = window[Int(Double(window.count - 1) * 0.9)]
                    // Without local contrast, energy alone cannot identify
                    // room tone as silence unless this source has clear speech
                    // elsewhere and the entire local window sits down at room tone.
                    if peak - floor >= minContrast {
                        if forSubtitles {
                            threshold = max(-65, min(-38, floor + 10, peak - 10))
                        } else {
                            threshold = max(-65, min(floor + 6, peak - 14))
                        }
                    } else if let ref {
                        if forSubtitles, peak <= min(ref.floor + 10, ref.peak - 12) {
                            threshold = max(-65, min(-38, max(floor, ref.floor) + 10, ref.peak - 10))
                        } else if !forSubtitles, peak <= min(ref.floor + 8, ref.peak - 14) {
                            threshold = max(-65, min(max(floor, ref.floor) + 6, ref.peak - 14))
                        } else {
                            threshold = -65
                        }
                    } else {
                        threshold = -65
                    }
                    // A noise gate can drive the lower percentile to -100 dB
                    // between words. Anchor to this recording's speech as well,
                    // unless the window has its own quieter speaker.
                    if let ref, ref.peak - ref.floor >= 22 {
                        let localSpeech = peak - floor >= minContrast && (peak > ref.peak - 14 ||
                            (peak - floor >= 18 && peak >= -50))
                        let voice = localSpeech ? min(ref.peak, peak) : ref.peak
                        let baseline = forSubtitles ? min(-40, voice - 13) : min(-42, voice - 15)
                        threshold = max(threshold, baseline)
                    }
                }
                if activity.levels[i] <= threshold {
                    if first == nil { first = i; quietThreshold = threshold }
                } else if let a = first {
                    if Double(i - a) * step >= 0.04 {
                        result.append(Quiet(start: Double(a) * step, end: Double(i) * step,
                                            region: regionID, thresholdDB: quietThreshold))
                    }
                    first = nil
                }
            }
            if let a = first, Double(hi - a) * step >= 0.04 {
                result.append(Quiet(start: Double(a) * step, end: min(end, Double(hi) * step),
                                    region: regionID, thresholdDB: quietThreshold))
            }
        }
        quiet = result.sorted { $0.start < $1.start }
        var groups: [PauseGroup] = []
        for interval in quiet {
            // An isolated click in a pause must not become a caption onset.
            // Keep the narrower grouping for intervals offered for deletion.
            if let last = groups.last,
               interval.start - last.end <= (forSubtitles && last.end - last.start >= 0.08
                   && interval.end - interval.start >= 0.08 ? 0.040_001 : 0.020_001),
               (last.quietSeconds + interval.end - interval.start) / (interval.end - last.start) >= 0.85 {
                groups[groups.count - 1].end = interval.end
                groups[groups.count - 1].quietSeconds += interval.end - interval.start
                groups[groups.count - 1].regions.insert(interval.region)
            } else {
                groups.append(PauseGroup(start: interval.start, end: interval.end,
                    quietSeconds: interval.end - interval.start, regions: [interval.region]))
            }
        }
        pauseGroups = groups
    }

    func groups(from: Double, to: Double) -> [PauseGroup] {
        Self.overlapping(in: pauseGroups, from: from, to: to, start: \.start, end: \.end)
    }

    func intervals(from: Double, to: Double) -> [Quiet] {
        Self.overlapping(in: quiet, from: from, to: to, start: \.start, end: \.end)
    }

    private static func overlapping<T>(
        in sorted: [T],
        from: Double,
        to: Double,
        start: KeyPath<T, Double>,
        end: KeyPath<T, Double>
    ) -> [T] {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid][keyPath: end] < from { lo = mid + 1 } else { hi = mid }
        }
        var result: [T] = []
        while lo < sorted.count, sorted[lo][keyPath: start] <= to {
            result.append(sorted[lo]); lo += 1
        }
        return result
    }

    /// A suggested quiet point may fall inside an ASR run. Return it as
    /// evidence; the cut resolver never substitutes it for an explicit time.
    func candidate(from: Double, to: Double, anchor: Double, region: Int?) -> Quiet? {
        intervals(from: from, to: to).filter { region == nil || $0.region == region }.min {
            func distance(_ span: Quiet) -> Double {
                max(span.start - anchor, anchor - span.end, 0)
            }
            if abs(distance($0) - distance($1)) > 0.000_01 { return distance($0) < distance($1) }
            return $0.end - $0.start > $1.end - $1.start
        }
    }

    /// Always keep fine samples at an edit edge, independently of the optional
    /// broad waveform page. The window can include audio about to be removed.
    func edgeEvidence(at time: Double, from lower: Double, to upper: Double) -> [String: Any] {
        let from = max(lower, time - 0.15, 0)
        let to = min(upper, time + 0.15, activity.duration)
        guard to > from else { return ["time": time, "measured": false] }
        let step = activity.frameDuration
        // Whole measurement bins only, so a neighbouring recording cannot
        // leak into this edge's measurements.
        let lo = max(0, min(activity.levels.count, Int(ceil(from / step))))
        let hi = max(lo, min(activity.levels.count, Int(floor(to / step))))
        func peak(from a: Double, to b: Double) -> Double? {
            let first = max(lo, min(hi, Int(ceil(a / step))))
            let last = max(first, min(hi, Int(floor(b / step))))
            return activity.levels[first..<last].max().map { Double($0.rounded()) }
        }
        var result: [String: Any] = ["time": time, "measured": hi > lo,
            "waveform": ["start": Double(lo) * step, "step": step,
                "peakDBFS": activity.levels[lo..<hi].map { Double($0.rounded()) }] as [String: Any],
            "lowEnergy": intervals(from: from, to: to).compactMap { quiet -> [String: Any]? in
                let a = max(quiet.start, from), b = min(quiet.end, to)
                guard b > a else { return nil }
                return ["start": a, "end": b, "thresholdDB": quiet.thresholdDB]
            }]
        result["before30msPeakDBFS"] = peak(from: time - 0.03, to: time)
        result["after30msPeakDBFS"] = peak(from: time, to: time + 0.03)
        return result
    }

    func description(from: Double, to: Double, includeWaveform: Bool, includeIntervals: Bool = true) -> [String: Any] {
        func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
        let matched = intervals(from: from, to: to)
        var result: [String: Any] = [
            "measurementStep": activity.frameDuration,
            "lowEnergyCount": matched.count,
            "meaning": "Low energy is measured independently of ASR words; it can include breaths or weak speech. Absence of a quiet span does not prove continuous speech.",
        ]
        if !matched.isEmpty {
            let sortedThresholds = matched.map(\.thresholdDB).sorted()
            result["medianThresholdDB"] = Double((sortedThresholds[sortedThresholds.count / 2] * 10).rounded() / 10)
        }
        if includeIntervals {
            result["lowEnergy"] = matched.map {
                ["start": rounded($0.start), "end": rounded($0.end), "recording": $0.region,
                 "thresholdDB": Double(($0.thresholdDB * 10).rounded() / 10)] as [String: Any]
            }
        }
        if includeWaveform {
            let step = activity.frameDuration
            let lo = max(0, min(activity.levels.count, Int(floor(from / step))))
            let hi = max(lo, min(activity.levels.count, Int(ceil(to / step))))
            // Peak bins retain short consonants. Detail increases naturally
            // when the caller requests a smaller window.
            let stride = max(Int(ceil(Double(hi - lo) / 1500)), 1)
            let bins = Swift.stride(from: lo, to: hi, by: stride).map { i in
                Double((activity.levels[i..<min(i + stride, hi)].max() ?? -120).rounded())
            }
            result["waveform"] = ["start": Double(lo) * step, "end": min(to, activity.duration),
                                  "step": Double(stride) * step, "peakDBFS": bins]
        }
        return result
    }
}
