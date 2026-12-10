import Foundation

extension SpeechEditAnalysis {
    private static func round3(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
    private static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    /// Small acoustic breaks are grouped for review, not deleted. Brief
    /// activity remains explicit so a breath/click is not described as silence.
    func pauseGroupDescription(from: Double, to: Double, frameRate: Int? = nil,
                               minDuration: Double = 0.08) -> [[String: Any]] {
        acoustics.pauseGroups.enumerated().compactMap { index, group in
            let span = group.end - group.start
            guard group.end > from, group.start < to, span >= minDuration else { return nil }
            var row: [String: Any] = [
                "id": index,
                "start": Self.round3(group.start),
                "end": Self.round3(group.end),
                "duration": Self.round3(span),
                "quietSeconds": Self.round3(group.quietSeconds),
                "briefActivitySeconds": Self.round3(group.briefActivitySeconds),
                "recordings": group.regions.sorted(),
                "context": pauseContext(from: group.start, to: group.end),
            ]
            if span > 0.04 {
                row["acousticInterior"] = ["start": Self.round3(group.start + 0.02),
                                           "end": Self.round3(group.end - 0.02)]
            }
            if let frameRate { row["durationFrames"] = Self.round1(span * Double(frameRate)) }
            return row
        }
    }

    /// Per-source scoreboard of noticeable pauses across the whole timeline so
    /// later/imported recordings cannot be overlooked during multi-page review.
    func programPauseSummary() -> [String: Any] {
        let over350 = acoustics.pauseGroups.filter { $0.end - $0.start >= 0.35 }
        let over500 = over350.filter { $0.end - $0.start >= 0.5 }
        let over1s = over500.filter { $0.end - $0.start >= 1.0 }

        var sourceOrder: [UUID] = []
        var sourceSpans: [UUID: (start: Double, end: Double, duration: Double, regionIndices: Set<Int>)] = [:]
        for (idx, region) in regions.enumerated() {
            if sourceSpans[region.sourceID] == nil {
                sourceOrder.append(region.sourceID)
                sourceSpans[region.sourceID] = (region.start, region.end, region.end - region.start, [idx])
            } else if var entry = sourceSpans[region.sourceID] {
                entry.start = min(entry.start, region.start)
                entry.end = max(entry.end, region.end)
                entry.duration += region.end - region.start
                entry.regionIndices.insert(idx)
                sourceSpans[region.sourceID] = entry
            }
        }
        let bySource: [[String: Any]] = sourceOrder.compactMap { sourceID in
            guard let info = sourceSpans[sourceID] else { return nil }
            let srcGroups = over350.filter { !$0.regions.isDisjoint(with: info.regionIndices) }
            let src500 = srcGroups.filter { $0.end - $0.start >= 0.5 }
            let src1s = src500.filter { $0.end - $0.start >= 1.0 }
            return [
                "sourceId": sourceID.uuidString,
                "start": Self.round3(info.start),
                "end": Self.round3(info.end),
                "duration": Self.round3(info.duration),
                "over350msCount": srcGroups.count,
                "over350msSeconds": Self.round3(srcGroups.reduce(0) { $0 + ($1.end - $1.start) }),
                "over500msCount": src500.count,
                "over1sCount": src1s.count,
            ]
        }
        return [
            "over350msCount": over350.count,
            "over350msSeconds": Self.round3(over350.reduce(0) { $0 + ($1.end - $1.start) }),
            "over500msCount": over500.count,
            "over500msSeconds": Self.round3(over500.reduce(0) { $0 + ($1.end - $1.start) }),
            "over1sCount": over1s.count,
            "bySource": bySource,
        ]
    }

    private func quietCoverage(from start: Double, to end: Double) -> Double {
        guard end > start else { return 0 }
        return acoustics.intervals(from: start, to: end).reduce(0) {
            $0 + max(0, min(end, $1.end) - max(start, $1.start))
        }
    }

    /// Excludes non-spoken punctuation tokens and ASR edge-bleed where a
    /// neighbouring word's voiced energy sits outside the pause while its
    /// recognizer box intrudes into silent audio. Genuine soft words inside the
    /// pause and single tokens spanning both sides remain visible.
    private func isGenuineSpokenPauseOverlap(wordIndex: Int, pauseStart: Double, pauseEnd: Double) -> Bool {
        let word = transcript.words[wordIndex]
        guard Self.isSpoken(word.text) else { return false }
        let overlapStart = max(word.start, pauseStart)
        let overlapEnd = min(word.end, pauseEnd)
        guard overlapEnd > overlapStart else { return false }
        let crossesLeft = word.start < pauseStart - 0.02
        let crossesRight = word.end > pauseEnd + 0.02
        // A single recognizer token spanning across both sides of the pause
        // cannot be silently trimmed without splitting that token.
        if crossesLeft && crossesRight { return true }
        let insideDuration = overlapEnd - overlapStart
        let insideVoiced = max(0, insideDuration - quietCoverage(from: overlapStart, to: overlapEnd))
        if crossesLeft {
            let leftOutside = pauseStart - word.start
            let leftVoiced = max(0, leftOutside - quietCoverage(from: word.start, to: pauseStart))
            if leftVoiced >= 0.025 && insideVoiced < 0.025 { return false }
        }
        if crossesRight {
            let rightOutside = word.end - pauseEnd
            let rightVoiced = max(0, rightOutside - quietCoverage(from: pauseEnd, to: word.end))
            if rightVoiced >= 0.025 && insideVoiced < 0.025 { return false }
        }
        return true
    }

    func pauseContext(from: Double, to: Double) -> [String: Any] {
        let words = transcript.words
        let indices = words.indices.filter { words[$0].end > from - 1 && words[$0].start < to + 1 }
        guard let first = indices.first, let last = indices.last else { return [:] }
        let overlapping = indices.filter {
            words[$0].start < to && words[$0].end > from
                && isGenuineSpokenPauseOverlap(wordIndex: $0, pauseStart: from, pauseEnd: to)
        }
        return ["from": first, "to": last, "text": Self.text(words[first...last]),
                "overlappingWords": overlapping]
    }

    /// Map retained actionable pause candidates into the new clock, including
    /// those inside kept sentences. Filtering out sub-250 ms syllable micro-gaps
    /// keeps post-cut review focused on noticeable dead air across all sources.
    func remainingPauseReview(after cuts: [Span], frameRate: Int) -> [String: Any] {
        let cuts = cuts.sorted { $0.start < $1.start }
        var retained: [(range: Span, removedBefore: Double)] = []
        var previousEnd = 0.0, removed = 0.0
        for cut in cuts {
            if cut.start > previousEnd {
                retained.append((Span(start: previousEnd, end: cut.start), removed))
            }
            removed += cut.duration
            previousEnd = cut.end
        }
        if previousEnd < duration { retained.append((Span(start: previousEnd, end: duration), removed)) }
        struct Candidate {
            let start: Double
            var end: Double
            var originals: [Span]
            var briefActivity: Bool
        }
        var candidates: [Candidate] = []
        for group in acoustics.pauseGroups {
            for kept in retained {
                let a = max(group.start, kept.range.start), b = min(group.end, kept.range.end)
                guard b > a else { continue }
                let start = a - kept.removedBefore, end = b - kept.removedBefore
                if let last = candidates.last, abs(last.end - start) < 0.000_01 {
                    candidates[candidates.count - 1].end = end
                    candidates[candidates.count - 1].originals.append(.init(start: a, end: b))
                    candidates[candidates.count - 1].briefActivity = last.briefActivity || group.briefActivitySeconds > 0.000_01
                } else {
                    candidates.append(Candidate(start: start, end: end, originals: [.init(start: a, end: b)],
                        briefActivity: group.briefActivitySeconds > 0.000_01))
                }
            }
        }
        let visible = candidates.filter { $0.end - $0.start >= 0.25 }
        let rows = visible.map { candidate -> [String: Any] in
            let first = candidate.originals.first!, last = candidate.originals.last!
            let span = candidate.end - candidate.start
            var row: [String: Any] = [
                "start": Self.round3(candidate.start),
                "end": Self.round3(candidate.end),
                "duration": Self.round3(span),
                "durationFrames": Self.round1(span * Double(frameRate)),
                "containsBriefActivity": candidate.briefActivity,
                "acousticInterior": ["start": Self.round3(candidate.start + 0.02),
                                     "end": Self.round3(candidate.end - 0.02)],
                "before": pauseContext(from: max(0, first.start - 1), to: first.start),
                "after": pauseContext(from: last.end, to: min(duration, last.end + 1)),
            ]
            row["originalPieces"] = candidate.originals.map { ["start": Self.round3($0.start), "end": Self.round3($0.end)] }
            return row
        }
        return [
            "count": visible.count,
            "totalSeconds": Self.round3(visible.reduce(0) { $0 + $1.end - $1.start }),
            "over350ms": visible.filter { $0.end - $0.start >= 0.35 }.count,
            "atLeastHalfSecond": visible.filter { $0.end - $0.start >= 0.5 }.count,
            "over1s": visible.filter { $0.end - $0.start >= 1.0 }.count,
            "candidates": rows,
            "timeBasis": "start/end/acousticInterior use the edited timeline. originalPieces and context word IDs use the original analysis.",
            "meaning": "Retained low-energy pauses (>= 0.25 s), including within kept sentences. Grouping bridges at most 20 ms of brief activity, reported separately. Non-demo pauses >= 0.35 s should normally be tightened so no section or imported recording retains loose dead air.",
        ]
    }
}
