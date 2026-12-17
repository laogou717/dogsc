import Foundation

extension SpeechEditAnalysis {
    /// Dense retakes and many existing cuts can make even a short review
    /// larger than the assistant can comfortably read in one tool result.
    /// Reduce the time window, never truncate tables or renumber words. Leave
    /// space for screen activity and source metadata added by the bridge.
    func reviewPage(from: Double, through limit: Double, frameRate: Int, includeWords: Bool) throws
        -> (data: [String: Any], end: Double) {
        let target = 18 * 1024
        var end = limit
        while true {
            try Task.checkCancellation()
            let page = speechReview(from: from, to: end, frameRate: frameRate, includeWords: includeWords)
            let span = end - from
            guard includeWords, span > 6 else { return (page, end) }
            let bytes = try JSONSerialization.data(withJSONObject: page).count
            guard bytes > target else { return (page, end) }
            let length = max(6, floor(span * Double(target) / Double(bytes) * 0.9))
            let next = from + length
            guard next > from, next < end else { return (page, end) }
            end = next
        }
    }

    /// Read the takes before choosing cuts. Keep absolute word IDs so a short
    /// waveform query can resolve an edit without re-transcribing a page.
    func speechReview(from: Double, to: Double, frameRate: Int, includeWords: Bool = false) -> [String: Any] {
        let words = transcript.words
        func r(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }
        func intersects(_ start: Int, _ end: Int) -> Bool {
            words[end].end > from && words[start].start < to
        }
        let visible = units.indices.filter { intersects(units[$0].from, units[$0].to) }
        var lines: [[String: Any]] = []
        if let first = visible.first, let last = visible.last {
            for i in max(0, first - 1)...min(units.count - 1, last + 1) {
                let unit = units[i]
                var line: [String: Any] = ["from": unit.from, "to": unit.to, "text": unit.text,
                    "start": r(words[unit.from].start), "end": r(words[unit.to].end)]
                if i < first || i > last { line["contextOnly"] = true }
                lines.append(line)
            }
        }

        // Collapse pairs into a chronological list. The same shared phrase
        // can be part of a correction, a false start or intentional emphasis.
        var anchors: [String: Set<Int>] = [:]
        for match in repetitions.matches where intersects(match.firstFrom, match.firstTo)
                || intersects(match.secondFrom, match.secondTo) {
            anchors[match.text, default: []].formUnion([match.firstFrom, match.secondFrom])
        }
        let takes: [[String: Any]] = anchors.map { (text: $0.key, ids: $0.value.sorted()) }
            .sorted { ($0.ids.first ?? 0, $0.text) < ($1.ids.first ?? 0, $1.text) }
            .map { group in
                ["text": group.text, "wordIDs": group.ids, "seconds": group.ids.map { r(words[$0].start) }]
            }
        let fillers: [[String: Any]] = words.indices.compactMap { i in
            let word = words[i]
            guard intersects(i, i), Self.isSpoken(word.text),
                  !Self.isSpoken(subtitleAlignment.captionWording[i]) else { return nil }
            return ["i": i, "s": r(word.start), "t": word.text]
        }
        let pauses: [[String: Any]] = acoustics.pauseGroups.enumerated().compactMap { i, group in
            guard group.end > from, group.start < to, group.end - group.start >= 0.25 else { return nil }
            return ["id": i, "start": r(group.start), "end": r(group.end)]
        }
        var page: [String: Any] = [
            "analysisId": id, "outputDuration": r(duration), "videoFrameRate": frameRate,
            "window": ["start": from, "end": to], "units": lines, "takeAnchors": takes,
            "takeComparisons": takeComparison.review(units: units, words: words, from: from, to: to),
            "fillerCandidates": fillers, "pauseGroups": pauses,
            "defaultKeepSeconds": r(Self.defaultPauseKeep(frameRate: frameRate)),
            "isolatedSounds": isolatedSounds(from: from, to: to),
            "joins": regions.dropFirst().filter { $0.start >= from && $0.start < to }.map { r($0.start) },
            "next": "Compare whole takes including rephrased attempts in takeComparisons. Review adjacent units for continuations and unique facts. Prefer the last complete correct take. Review isolatedSounds including missing speech, abandoned takes, muttering and weak fragments. Check quieterByDB against the nearby voice. Do not join unrelated takes by closing a pause. Use tightenPausesIn [{start,end}] for reviewed narration only. Continuous screen activity alone is not a reason to keep dead air. Check boundaries with speechReview=false, includeWords=true in short windows. Review proposed deletions with audio_preview_cuts. Never cut context outside scope."
        ]
        if includeWords {
            // Keep global IDs, including punctuation. Describe each measured
            // boundary once instead of copying it onto both words, every unit
            // and each occurrence of a repeated phrase.
            page["wordColumns"] = ["id", "start", "end", "raw"]
            page["edgeColumns"] = ["beforeWord", "evidence", "suggestedAfterLeft", "suggestedBeforeRight"]
            var rows: [[Any]] = [], edges: [[Any]] = []
            if let first = visible.first, let last = visible.last {
                let lower = units[first].from, upper = units[last].to
                for index in lower...upper {
                    let word = words[index]
                    rows.append([index, r(word.start), r(word.end), word.text])
                }
                for boundary in boundaries[lower...(upper + 1)] {
                    guard boundary.quiet != nil || boundary.evidence == "existing_edit" else { continue }
                    edges.append([boundary.beforeWord, boundary.evidence,
                                  boundary.cutAfterLeft.map(r) as Any? ?? NSNull(),
                                  boundary.cutBeforeRight.map(r) as Any? ?? NSNull()])
                }
            }
            page["wordRows"] = rows
            page["edgeRows"] = edges
            page["joinReview"] = joinDescription(from: from, to: to, frameRate: frameRate, compact: true)
            if from == 0 { page["programPauseSummary"] = programPauseSummary() }
            page["next"] = "Read all units and compare attempts across pages. wordRows are raw global tokens. edgeRows only list low-energy candidates and existing edits, never automatic cuts. Check ambiguous words, soft edges and suspect joins in focused <=30 s detail windows. Use audio_preview_cuts before committing. Preserve demos and out-of-scope material."
        }
        if to < duration { page["nextStart"] = to }
        return page
    }

    /// Project the raw transcript through sorted, merged cuts. Word midpoints
    /// only estimate readability. Never feed this estimate back into timing.
    func previewCuts(_ cuts: [(Double, Double)], frameRate: Int = 60) -> [String: Any] {
        let words = transcript.words
        var retained: [[String: Any]] = []
        var crossing: [Int] = []
        var removedSpeech = Set<Int>()
        var remainingFillers: [[String: Any]] = []
        var cursor = 0, runStart: Int?, runRegion = 0
        func finishRun(before end: Int) {
            guard let start = runStart, end > start else { return }
            retained.append(["from": start, "to": end - 1,
                             "text": Self.text(words[start..<end])])
            runStart = nil
        }
        for (i, word) in words.enumerated() {
            while cursor < cuts.count && cuts[cursor].1 <= word.start { cursor += 1 }
            // Raw timestamps may begin in a discarded pause or in the
            // preceding syllable. Keep the original text (even fillers),
            // but estimate its position from the measured spoken interval.
            let spoken = subtitleAlignment.words[i]
            let middle = (spoken.start + spoken.end) / 2
            var removed = false
            var region = cursor
            var index = cursor
            while index < cuts.count, cuts[index].0 < word.end {
                let (a, b) = cuts[index]
                if a <= middle && middle < b { removed = true }
                if b <= middle { region = index + 1 }
                if Self.isSpoken(word.text), crossing.last != i,
                   [a, b].contains(where: { edge in
                       edge > word.start + 0.035 && edge < word.end - 0.035 &&
                       acoustics.intervals(from: edge - 0.01, to: edge + 0.01).isEmpty
                   }) { crossing.append(i) }
                index += 1
            }
            if removed || region != runRegion { finishRun(before: i) }
            if Self.isSpoken(word.text) && !Self.isSpoken(subtitleAlignment.captionWording[i]) {
                if !removed {
                    remainingFillers.append(["i": i, "t": word.text, "s": Self.round(spoken.start)])
                }
            } else if removed && Self.isSpoken(word.text) {
                removedSpeech.insert(i)
            }
            if !removed && runStart == nil { runStart = i; runRegion = region }
        }
        finishRun(before: words.count)
        let remaining = retainedPauses(after: cuts.map { Span(start: $0.0, end: $0.1) })
        let loose = remaining.filter {
            $0.end - $0.start >= 0.25 || ($0.originals.count > 1 && ($0.end - $0.start) * Double(frameRate) > 4.01)
        }.sorted { $0.end - $0.start > $1.end - $1.start }
        func summary(_ pause: RetainedPause) -> [String: Any] {
            ["outputStart": Self.round(pause.start),
             "frames": Int(((pause.end - pause.start) * Double(frameRate)).rounded()),
             "originalPieces": pause.originals.map { [Self.round($0.start), Self.round($0.end)] }]
        }
        let joins = loose.filter { $0.originals.count > 1 }
        let fragments = isolatedSounds(from: 0, to: duration, after: cuts)
        // Quiet intervals interrupted by a breath or a click can otherwise
        // leave tiny standalone clips. Never discard them on volume alone.
        var remnants: [[String: Any]] = []
        var wordCursor = 0
        for (left, right) in zip(cuts, cuts.dropFirst()) {
            let a = left.1, b = right.0
            guard b - a <= 0.25 else { continue }
            while wordCursor < words.count, words[wordCursor].end <= a { wordCursor += 1 }
            let ids = words.indices[wordCursor...].prefix { words[$0].start < b }.filter { i in
                let w = subtitleAlignment.words[i]
                return Self.isSpoken(w.text) && w.end > a && w.start < b
            }
            remnants.append(["start": Self.round(a), "end": Self.round(b),
                             "text": ids.map { words[$0].text }.joined(), "wordIDs": Array(ids)])
        }
        let attempts = takeComparison.review(units: units, words: words, from: 0, to: duration, removed: removedSpeech)
        return [
            "blockedCuts": unsafeSpeechCuts(cuts).map(\.description),
            "remainingTakeCount": attempts.count, "remainingTakes": Array(attempts.prefix(24)),
            "remainingFillerCount": remainingFillers.count, "remainingFillers": Array(remainingFillers.prefix(48)),
            "loosePauseCount": loose.count, "longestRemainingPauses": loose.prefix(16).map(summary),
            "looseJoinCount": joins.count, "looseJoins": joins.prefix(24).map(summary),
            "fragmentJoins": Array(fragments.prefix(16)), "fragmentJoinCount": fragments.count,
            "shortRemnants": remnants,
            "analysisId": id, "previewOnly": true, "cutCount": cuts.count,
            "estimatedDuration": duration - cuts.reduce(0) { $0 + ($1.1 - $1.0) },
            "retained": retained, "checkWordIDs": crossing,
            "basis": "Estimated by waveform-refined word midpoints. Each row is a kept run. Remove or revise blockedCuts before submitting. Check remainingTakes and remainingFillers in context. These are samples for review, not deletion instructions. Review fragmentJoins for unrelated short utterances attached to another take and shortRemnants for stray clips between cuts. Inspect remaining pauses in originalPieces (pre-cut seconds), especially >4 frames at joins. Check adjacent rows for incomplete restarts and lost facts. Inspect checkWordIDs in the original audio before applying. No timeline changes."
        ]
    }
}

extension SpeechEditAnalysis {
    /// Very short islands between two long rests are often omitted from the
    /// transcript or attached to the next sentence. Include unlabelled sound.
    private func isolatedSounds(from: Double, to: Double, after cuts: [(Double, Double)]? = nil) -> [[String: Any]] {
        let words = subtitleAlignment.words
        var result: [[String: Any]] = []
        var cursor = 0, cutCursor = 0
        let pauses = acoustics.pauseGroups
        for (left, right) in zip(pauses, pauses.dropFirst()) {
            let a = left.end, b = right.start
            guard b > from, a < to, (0.05...0.70).contains(b - a),
                  left.end - left.start >= 0.30, right.end - right.start >= 0.30 else { continue }
            if let cuts {
                // Review what happens to an isolated utterance when only
                // its surrounding silence is cut, even if ASR missed it.
                while cutCursor < cuts.count, cuts[cutCursor].1 <= left.start { cutCursor += 1 }
                let nearby = cuts[cutCursor...].prefix { $0.0 < right.end }
                func retained(_ start: Double, _ end: Double) -> Double {
                    end - start - nearby.reduce(0) { $0 + max(0, min($1.1, end) - max($1.0, start)) }
                }
                guard retained(a, b) >= (b - a) * 0.80,
                      min(retained(left.start, a), retained(b, right.end)) <= 0.25 else { continue }
            }
            while cursor < words.count, words[cursor].end <= a { cursor += 1 }
            let ids = words.indices[cursor...].prefix { words[$0].start < b }.filter {
                words[$0].end > a && Self.isSpoken(words[$0].text)
            }
            var row: [String: Any] = ["start": Self.round(a), "end": Self.round(b),
                "before": Self.round(a - left.start), "after": Self.round(right.end - b),
                "wordIDs": Array(ids), "text": ids.map { words[$0].text }.joined()]
            let activity = acoustics.activity
            let lo = max(0, Int(ceil(a / activity.frameDuration)))
            let hi = min(activity.levels.count, Int(floor(b / activity.frameDuration)))
            if lo < hi, let peak = activity.levels[lo..<hi].max() {
                row["peakDBFS"] = peak.rounded()
                // Use the same recording only. A nearby voice must be
                // sustained; a single mouse click is not a reference level.
                if let region = regions.first(where: { $0.audible && $0.start <= a && $0.end >= b }) {
                    let start = max(0, Int((max(a - 6, region.start) / activity.frameDuration).rounded(.up)))
                    let end = min(activity.levels.count, Int((min(b + 6, region.end) / activity.frameDuration).rounded(.down)))
                    if start <= lo, hi <= end {
                        let nearby = (activity.levels[start..<lo] + activity.levels[hi..<end])
                            .filter { $0 > activity.threshold }.sorted()
                        if Double(nearby.count) * activity.frameDuration >= 0.3 {
                            let voice = nearby[Int(Double(nearby.count - 1) * 0.9)]
                            if voice > peak { row["quieterByDB"] = (voice - peak).rounded() }
                        }
                    }
                }
            }
            result.append(row)
        }
        return result
    }

    struct UnsafeSpeechCut {
        let start: Double
        let end: Double
        let removed: String
        let repeated: String
        let reason: String
        var description: [String: Any] {
            ["start": start, "end": end, "removed": removed, "repeated": repeated, "reason": reason]
        }
    }

    /// The recognizer may duplicate a word even within one continuous take.
    /// Do not let removing a short restart consume distinct adjacent words
    /// or splice through voiced syllables. Whole-take edits remain possible.
    func unsafeSpeechCuts(_ cuts: [(Double, Double)]) -> [UnsafeSpeechCut] {
        let words = subtitleAlignment.words
        let wording = subtitleAlignment.captionWording
        var risks: [UnsafeSpeechCut] = []
        var cursor = 0
        for (start, end) in cuts where end - start <= 1.25 {
            while cursor < words.count, words[cursor].end <= start { cursor += 1 }
            let nearby = words.indices[cursor...].prefix { words[$0].start < end }
            let removed = nearby.filter { i in
                let mid = (words[i].start + words[i].end) / 2
                return start <= mid && mid < end && Self.isSpoken(wording[i])
            }
            guard let first = removed.first, let last = removed.last else { continue }
            let text = Self.text(words[first...last])
            let quiet = acoustics.intervals(from: start - 0.03, to: end + 0.03)
            func clean(_ edge: Double) -> Bool {
                edge == 0 || edge >= duration || quiet.contains { $0.start <= edge + 0.01 && $0.end >= edge - 0.01 }
                    || regions.dropFirst().contains { abs($0.start - edge) < 0.000_01 }
            }
            let clipped = [start, end].contains { edge in
                !clean(edge) &&
                nearby.contains { words[$0].start + 0.035 < edge && edge < words[$0].end - 0.035
                    && Self.isSpoken(wording[$0]) }
            }
            // A quiet even a few syllables away does not establish a clean
            // boundary between two ASR "copies" in one continuous breath.
            if let match = repetitions.matches.first(where: {
                guard $0.text.count <= 3,
                      words[$0.secondFrom].start - words[$0.firstTo].end < 0.18 else { return false }
                if first <= $0.secondTo && last >= $0.firstFrom {
                    // Deleting a partial copy, or the end of one and start
                    // of the other, can splice two syllables together.
                    return first > $0.firstFrom || last < $0.secondTo
                }
                // Also catch small holes immediately beside a restart.
                // Both cuts must be internal to the same continuous phrase.
                guard text.count <= 3, !clean(start), !clean(end) else { return false }
                return (last + 1 == $0.firstFrom && words[$0.firstFrom].start - words[last].end < 0.10)
                    || ($0.secondTo + 1 == first && words[first].start - words[$0.secondTo].end < 0.10)
            }), clipped || !clean(start) || !clean(end) || removed.contains(where: {
                $0 < match.firstFrom || $0 > match.secondTo
            }) {
                risks.append(.init(start: start, end: end, removed: text, repeated: match.text,
                    reason: "Short restart overlaps other speech or lacks a clean boundary. Keep the continuous phrase."))
            } else if end - start < 0.24, text.count == 1,
                      !quiet.contains(where: { $0.start <= start + 0.01 && $0.end >= start - 0.01 }),
                      (clipped || (last + 1 < words.count && words[last + 1].text == text)) {
                risks.append(.init(start: start, end: end, removed: text, repeated: "",
                    reason: "Single-syllable cut inside continuous speech. Keep it or find a real break."))
            }
        }
        return risks
    }
}
