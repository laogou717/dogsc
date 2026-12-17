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

    /// A pause on the new clock and the original intervals it came from.
    struct RetainedPause {
        let start: Double
        var end: Double
        var originals: [Span]
        var briefActivity: Bool
    }

    /// A cut in the middle of one pause still leaves the sum of both
    /// margins audible. Also combine margins from two different pauses.
    func retainedPauses(after cuts: [Span]) -> [RetainedPause] {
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
        var candidates: [RetainedPause] = []
        var cursor = 0
        for group in acoustics.pauseGroups {
            while cursor < retained.count, retained[cursor].range.end <= group.start { cursor += 1 }
            for kept in retained[cursor...] {
                if kept.range.start >= group.end { break }
                let a = max(group.start, kept.range.start), b = min(group.end, kept.range.end)
                guard b > a else { continue }
                let start = a - kept.removedBefore, end = b - kept.removedBefore
                if let last = candidates.last, abs(last.end - start) < 0.000_01 {
                    candidates[candidates.count - 1].end = end
                    candidates[candidates.count - 1].originals.append(.init(start: a, end: b))
                    candidates[candidates.count - 1].briefActivity = last.briefActivity || group.briefActivitySeconds > 0.000_01
                } else {
                    candidates.append(RetainedPause(start: start, end: end, originals: [.init(start: a, end: b)],
                        briefActivity: group.briefActivitySeconds > 0.000_01))
                }
            }
        }
        return candidates
    }

    /// Apply pacing only inside narration windows selected after reviewing the
    /// visuals. Work on the retained clock so two margins at a splice share
    /// one allowance. Return original seconds for the same ripple transaction.
    func tighteningPauses(in windows: [Span], after cuts: [Span], preserving explicit: [Span],
                          frameRate: Int) -> Resolution {
        let margin = Self.defaultPauseKeep(frameRate: frameRate) / 2
        let edges = Set(cuts.flatMap { [$0.start, $0.end] })
        let words = subtitleAlignment.words
        var ranges: [Span] = []
        var evidence: [[String: Any]] = []
        var cursor = 0
        for pause in retainedPauses(after: cuts) {
            guard let first = pause.originals.first, let last = pause.originals.last,
                  windows.contains(where: { $0.start <= first.start && $0.end >= last.end }),
                  !explicit.contains(where: { $0.start < last.end && $0.end > first.start }) else { continue }
            let atStart = first.start == 0 || edges.contains(first.start)
            let atEnd = last.end >= duration - acoustics.activity.frameDuration || edges.contains(last.end)
            let join = atStart || atEnd || pause.originals.count > 1
            let length = pause.end - pause.start
            guard length >= 0.25 - 0.000_01 || (join && length * Double(frameRate) > 4.01) else { continue }

            // A softly spoken word can be below the local energy threshold.
            // Check only retained pieces: a rejected take between them is gone.
            while cursor < words.count && words[cursor].end <= first.start { cursor += 1 }
            var protected: [Int] = []
            var left = first.start, right = last.end
            var innerStart = last.end, innerEnd = first.start
            for piece in pause.originals {
                let indices = words.indices[cursor...].prefix { transcript.words[$0].start < piece.end }
                for i in indices where Self.isSpoken(words[i].text) {
                    let word = words[i]
                    let a = max(piece.start, word.start), b = min(piece.end, word.end)
                    guard b > a else { continue }
                    // Threshold crossing can be earlier than the end of a
                    // fading syllable. Don't discard most of a short word
                    // just because its first few samples were louder.
                    let middle = (word.start + word.end) / 2
                    let shortWord = word.end - word.start <= 0.25 && a <= middle && middle < b
                    guard shortWord || isGenuineSpokenPauseOverlap(wordIndex: i, pauseStart: piece.start,
                                                                    pauseEnd: piece.end) else { continue }
                    protected.append(i)
                    if a <= first.start + 0.12 {
                        left = max(left, b)
                    } else if b >= last.end - 0.12 {
                        right = min(right, a)
                    } else {
                        innerStart = min(innerStart, a)
                        innerEnd = max(innerEnd, b)
                    }
                }
            }
            func trim(from left: Double, to right: Double, minimum: Double) -> Bool {
                let available = pause.originals.reduce(0.0) {
                    $0 + max(0, min(right, $1.end) - max(left, $1.start))
                }
                guard available >= minimum - 0.000_01 else { return false }
                let cutStart = left + (atStart && left == first.start ? 0 : margin)
                let cutEnd = right - (atEnd && right == last.end ? 0 : margin)
                for piece in pause.originals {
                    // A margin on an existing cut would leave a tiny clip.
                    let a = max(piece.start, cutStart)
                    let b = min(piece.end, cutEnd)
                    guard b - a > 1.0 / 120_000 else { continue }
                    ranges.append(.init(start: a, end: b))
                    evidence.append(["start": a, "end": b, "evidence": join ? "join_margin" : "narration_pause"])
                }
                return true
            }
            if innerStart < innerEnd {
                // Leave the entire quiet utterance for take review, including
                // all space between its words. Only trim clearly separate
                // waits outside it, within the approved narration window.
                _ = trim(from: left, to: min(innerStart, right), minimum: 0.60)
                _ = trim(from: max(innerEnd, left), to: right, minimum: 0.60)
                evidence.append(["start": first.start, "end": last.end, "protectedWords": protected,
                                 "evidence": "review_soft_speech"])
            } else if !protected.isEmpty {
                let trimmed = trim(from: left, to: right, minimum: 0.25)
                evidence.append(["start": first.start, "end": last.end, "protectedWords": protected,
                                 "evidence": trimmed ? "preserve_soft_edge" : "review_soft_speech"])
            } else {
                _ = trim(from: left, to: right, minimum: 0)
            }
        }
        return Resolution(ranges: ranges, evidence: evidence)
    }

    func remainingPauseReview(after cuts: [Span], frameRate: Int) -> [String: Any] {
        let visible = retainedPauses(after: cuts).filter { $0.end - $0.start >= 0.25 }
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
