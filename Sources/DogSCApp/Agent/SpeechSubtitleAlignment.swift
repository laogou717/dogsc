import Foundation
import RecorderCore

/// Inward corrections supported by measured quiet audio. An edit boundary
/// alone never assigns a token to a different clip.
struct SpeechSubtitleAlignment: Sendable {
    struct Bounds {
        var start: Double
        var end: Double
        var basis: [String]
    }
    struct Adjustment: Sendable {
        let index: Int
        let start: Double
        let end: Double
        let basis: String
    }

    let words: [SystemTranscriber.Word]
    let captionWording: [String]
    let adjustments: [Adjustment]
    let unresolvedWords: [Int]
    let lowEnergyWords: [Int]
    /// IDs of the first spoken tokens after a measured pause between words.
    let breakBeforeWords: Set<Int>
    /// A cut can make two sentences appear to be spoken in a single breath.
    /// Give the editor a semantic hint without shifting words or timing.
    let editedJoins: [Int: Double]
    private let rawWords: [SystemTranscriber.Word]
    private let acoustics: SpeechAcousticEvidence

    init(transcript: SystemTranscriber.Transcript, acoustics: SpeechAcousticEvidence,
         regions: [SpeechEditAnalysis.Region], sourceAcoustics: SpeechAcousticEvidence? = nil) {
        var result = transcript.words
        var changes: [Adjustment] = []
        var unresolved: [Int] = []
        var lowEnergy: [Int] = []
        let tolerance = acoustics.activity.frameDuration * 1.1
        func quietCoverage(_ start: Double, _ end: Double) -> Double {
            acoustics.intervals(from: start, to: end).reduce(0) {
                $0 + max(0, min(end, $1.end) - max(start, $1.start))
            }
        }
        let sortedRegions = regions.sorted { $0.start < $1.start }
        var regionCursor = 0
        for (index, word) in transcript.words.enumerated() where SpeechEditAnalysis.isSpoken(word.text) {
            var start = word.start, end = word.end
            var basis: [String] = []
            while regionCursor < sortedRegions.count, sortedRegions[regionCursor].end <= start {
                regionCursor += 1
            }
            var pieces: [SpeechEditAnalysis.Region] = []
            var scan = regionCursor
            while scan < sortedRegions.count, sortedRegions[scan].start < end {
                if sortedRegions[scan].end > start {
                    pieces.append(sortedRegions[scan])
                }
                scan += 1
            }
            if let onset = Self.lateOnset(word, acoustics: acoustics) {
                start = onset
                basis.append("sustained_late_onset")
            } else if pieces.count > 1 {
                let nonQuiet = pieces.filter { region in
                    let a = max(start, region.start), b = min(end, region.end)
                    return quietCoverage(a, b) < b - a - tolerance
                }
                if nonQuiet.count == 1, let owner = nonQuiet.first {
                    start = max(start, owner.start); end = min(end, owner.end)
                    basis.append("quiet_across_edit")
                }
            }
            let bounds = Self.refined(start: start, end: end, first: word, acoustics: acoustics)
            start = bounds.start; end = bounds.end; basis += bounds.basis
            if let sourceAcoustics, let onset = Self.onsetAfterSourcePause(
                start: start, end: end, acoustics: sourceAcoustics
            ) {
                start = onset
                basis.append("sustained_onset_after_source_pause")
            }
            if pieces.count > 1, !pieces.contains(where: { $0.audible && $0.start <= start && end <= $0.end }) {
                if pieces.count == 2, pieces.allSatisfy(\.audible), index > 0,
                   transcript.words[index - 1].end >= start - 0.06,
                   let onset = Self.onsetAcrossEdit(word: word, cut: pieces[1].start, activity: acoustics.activity),
                   onset > start, onset < end - 0.04 {
                    start = onset
                    basis.append("onset_after_edit_tail")
                } else {
                    unresolved.append(index)
                }
            }
            if quietCoverage(word.start, word.end) >= (word.end - word.start) * 0.8 {
                lowEnergy.append(index)
            }
            if end > start, start != word.start || end != word.end {
                result[index] = .init(start: start, end: end, text: word.text, displayText: word.displayText)
                changes.append(Adjustment(index: index, start: start, end: end, basis: basis.joined(separator: "+")))
            }
        }
        words = result
        adjustments = changes
        unresolvedWords = unresolved
        lowEnergyWords = lowEnergy
        rawWords = transcript.words
        self.acoustics = acoustics
        let wording = SubtitleText.removingSpeechFillers(transcript.words.map { $0.displayText ?? $0.text })
        captionWording = wording
        let spoken = wording.indices.filter { SpeechEditAnalysis.isSpoken(wording[$0]) }
        var seam = min(1, sortedRegions.count)
        var breaks: Set<Int> = []
        var joins: [Int: Double] = [:]
        var clauseLength = 0
        for (left, right) in zip(spoken, spoken.dropFirst()) {
            clauseLength += wording[left].filter { $0.isLetter || $0.isNumber }.count
            let start = result[left].end, end = result[right].start
            while seam < sortedRegions.count && sortedRegions[seam].start < start - 0.10 { seam += 1 }
            var shortClausePause = false
            for region in sortedRegions[seam...].prefix(while: { $0.start <= end + 0.10 }) {
                guard let skipped = region.skippedBefore, skipped >= 0.5,
                      region.audible, abs(region.start - end) <= 0.10,
                      region.start > (result[left].start + start) / 2,
                      region.start <= (end + result[right].end) / 2 else { continue }
                joins[right] = skipped
                if (2...4).contains(clauseLength), region.start >= start, region.start <= end,
                   Self.hasSeparatedVoices(left: result[left], right: result[right],
                                           cut: region.start, activity: acoustics.activity) {
                    shortClausePause = true
                }
            }
            let acrossEdit = sortedRegions[seam...].prefix { $0.start <= end }.contains { $0.start >= start }
            if shortClausePause || Self.hasPause(from: start, to: end, acrossEdit: acrossEdit, acoustics: acoustics) {
                breaks.insert(right)
                clauseLength = 0
            }
        }
        breakBeforeWords = breaks
        editedJoins = joins
    }

    /// A tightened cut after a short clause can leave only a fraction of
    /// the original pause. Require sustained low energy at the actual join
    /// relative to speech on *both* sides. A source skip alone is not a pause.
    private static func hasSeparatedVoices(left: SystemTranscriber.Word, right: SystemTranscriber.Word,
                                           cut: Double, activity: SpeechActivity) -> Bool {
        guard right.start - left.end >= 0.15 - 0.000_01 else { return false }
        let levels = activity.levels, step = activity.frameDuration
        func frame(_ time: Double) -> Int { min(levels.count, max(0, Int((time / step).rounded()))) }
        let a = frame(left.end), b = frame(right.start), seam = frame(cut)
        guard a < b, seam >= a, seam < b,
              let before = levels[frame(max(left.start, left.end - 0.16))..<a].max(),
              let after = levels[b..<frame(min(right.end, right.start + 0.16))].max(),
              min(before, after) > activity.threshold else { return false }
        let quiet = min(-38, min(before, after) - 14)
        guard levels[seam] <= quiet else { return false }
        var lo = seam, hi = seam + 1
        while lo > a && levels[lo - 1] <= quiet { lo -= 1 }
        while hi < b && levels[hi] <= quiet { hi += 1 }
        return Double(hi - lo) * step >= 0.08 - 0.000_01
    }

    /// A recognizer run can include the previous syllable's tail on the left of
    /// a cut. Look for a real dip and a sustained attack on the right. Edits
    /// with continuous speech, clicks, or a word mostly on the left stay open
    /// for review. All times refer to the rendered voice, including speed edits.
    private static func onsetAcrossEdit(word: SystemTranscriber.Word, cut: Double,
                                        activity: SpeechActivity) -> Double? {
        let left = cut - word.start, right = word.end - cut
        guard left > 0, left <= 0.32, right >= max(0.10, left * 0.85),
              word.text.filter({ $0.isLetter && !$0.isASCII }).count <= 1 else { return nil }
        let step = activity.frameDuration, levels = activity.levels
        func frame(_ time: Double) -> Int {
            min(levels.count, max(0, Int((time / step).rounded())))
        }
        let seam = frame(cut), lo = frame(max(word.start, cut - 0.20))
        let hi = frame(min(word.end, cut + 0.16))
        guard lo < seam, seam < hi,
              let previous = levels[lo..<seam].max(), let peak = levels[seam..<hi].max() else { return nil }
        // Shorter than the 40 ms pause detector. Require the dip within one
        // frame of the seam and do not jump past a quieter initial syllable.
        let quiet = min(-38, min(previous, peak) - 14)
        let window = max(lo, seam - 1)..<min(hi, seam + 2)
        guard let dip = window.min(by: { levels[$0] < levels[$1] }), levels[dip] <= quiet else { return nil }
        var first = dip, after = dip + 1
        while first > lo && levels[first - 1] <= quiet { first -= 1 }
        while after < hi && levels[after] <= quiet { after += 1 }
        let onset = Double(after) * step
        guard Double(after - first) * step >= 0.02, onset >= cut - step,
              onset <= cut + 0.10, onset < word.end - 0.04,
              levels[after..<min(hi, frame(onset + 0.06))].filter({ $0 > quiet + 6 }).count >= 3 else { return nil }
        return max(cut, onset)
    }

    /// A long ASR token can own the whole wait before a word. If the
    /// mixed track's noise estimate disagrees with the source recording,
    /// its midpoint may still lie inside a proposed cut. Require a quiet
    /// prefix and a sustained attack in this token, never a neighbouring one.
    private static func onsetAfterSourcePause(start: Double, end: Double,
                                              acoustics: SpeechAcousticEvidence) -> Double? {
        guard end - start >= 0.60 else { return nil }
        let step = acoustics.activity.frameDuration, levels = acoustics.activity.levels
        guard let gap = acoustics.groups(from: start, to: end).first,
              gap.start <= start + step, gap.end >= (start + end) / 2,
              gap.end <= end - 0.04 + 0.000_01 else { return nil }
        let lo = max(0, Int((start / step).rounded()))
        let attack = Int((gap.end / step).rounded())
        let hi = min(levels.count, Int((min(end, gap.end + 0.06) / step).rounded()))
        guard lo < attack, attack < hi, let floorPeak = levels[lo..<attack].max(), floorPeak <= -42,
              levels[attack..<hi].filter({ $0 >= max(-42, floorPeak + 10) }).count * 3 >= (hi - attack) * 2
        else { return nil }
        return gap.end
    }

    /// Resolve a late attack before assigning a token to one side of
    /// a cut. The previous syllable may be the only audible part on the
    /// left, with the new attack within one measurement bin of the end.
    private static func lateOnset(_ word: SystemTranscriber.Word, acoustics: SpeechAcousticEvidence) -> Double? {
        let activity = acoustics.activity, step = activity.frameDuration
        guard word.end - word.start >= 0.30 else { return nil }
        let letters = word.text.filter { $0.isLetter || $0.isNumber }
        guard letters.count == 1, letters.first?.isASCII == false,
              let gap = acoustics.groups(from: word.start, to: word.end).last(where: {
                  $0.start - word.start <= 0.18 && $0.end - max(word.start, $0.start) >= 0.30 &&
                  $0.end >= word.end - 0.03 && $0.end <= word.end + step * 1.1
              }) else { return nil }
        let lo = Int((gap.end / step).rounded())
        let hi = min(activity.levels.count, lo + Int(ceil(0.06 / step)))
        guard lo < hi, Double(hi - lo) * step >= 0.04,
              activity.levels[lo..<hi].filter({ $0 >= max(activity.threshold, -42) }).count * 3 >= (hi - lo) * 2
        else { return nil }
        return min(gap.end, word.end - step)
    }

    private static func hasPause(from start: Double, to end: Double, acrossEdit: Bool,
                                 acoustics: SpeechAcousticEvidence) -> Bool {
        // A quiet join between separately recorded phrases is stronger
        // evidence than a breath inside a continuous sentence.
        let minimum = acrossEdit ? 0.22 : 0.40
        guard end - start >= minimum - 0.000_01 else { return false }
        return acoustics.groups(from: start, to: end).contains {
            min(end, $0.end) - max(start, $0.start) >= minimum - 0.000_01
        }
    }

    func internalBreaks(in range: ClosedRange<Int>) -> [Int] {
        guard let first = range.first(where: { SpeechEditAnalysis.isSpoken(captionWording[$0]) }) else { return [] }
        return (first...range.upperBound).dropFirst().filter(breakBeforeWords.contains)
    }

    /// Work inside this caption's actual token span. Removing leading silence
    /// can cross silent ASR tokens, but never borrows a later caption's words.
    func bounds(from: Int, to: Int) -> Bounds {
        let ids = (from...to).filter { SpeechEditAnalysis.isSpoken(rawWords[$0].text) }
        let first = ids.first ?? from, last = ids.last ?? to
        return Self.refined(start: words[first].start, end: words[last].end,
                            first: rawWords[first], acoustics: acoustics)
    }

    static func refined(start: Double, end: Double, first: SystemTranscriber.Word,
                        acoustics: SpeechAcousticEvidence) -> Bounds {
        var result = Bounds(start: start, end: end, basis: [])
        let groups = acoustics.groups(from: start, to: end)
        let tolerance = acoustics.activity.frameDuration * 1.1
        // A first ASR token often owns the whole pause before its syllable.
        // Keep the full measured pause, including isolated 10 ms noise bins,
        // instead of abandoning any correction longer than 120 ms.
        if let leading = groups.first(where: {
            $0.start <= start + tolerance && $0.end > start + 0.03 && $0.end < end - 0.03
        }) {
            result.start = max(start, leading.end)
            result.basis.append("measured_leading_pause")
        }
        // Some Chinese character ranges also include the preceding syllable's
        // tail. A substantial quiet gap inside a single-character token
        // separates that tail from the current syllable. Multiword runs do
        // not use this rule: their internal pause may be real wording.
        let letters = first.text.filter { $0.isLetter || $0.isNumber }
        let singleSyllable = letters.count == 1 && letters.first?.isASCII == false
        if singleSyllable, first.end - first.start >= 0.3,
           let gap = groups.last(where: {
               $0.start >= start && $0.start - first.start <= 0.18 && $0.end - $0.start >= 0.08
                   && $0.end <= first.end - 0.03
           }), gap.end > result.start {
            result.start = gap.end
            result.basis.append("onset_after_preceding_tail")
        }
        // A long token can cover a rest, a faint hesitation, another
        // pause and then the actual syllable. Require both pauses and a
        // distinct attack inside this same token before skipping the sound.
        if singleSyllable, result.start - first.start >= 0.40,
           let gap = groups.last(where: {
               $0.start > result.start && $0.start - result.start <= 0.18 &&
               $0.end - $0.start >= 0.06 && $0.end <= first.end - 0.025
           }) {
            let activity = acoustics.activity
            func peak(_ a: Double, _ b: Double) -> Float? {
                let lo = max(0, Int((a / activity.frameDuration).rounded()))
                let hi = min(activity.levels.count, Int((b / activity.frameDuration).rounded()))
                return hi > lo ? activity.levels[lo..<hi].max() : nil
            }
            if let early = peak(result.start, gap.start), early <= -33,
               let attack = peak(gap.end, min(first.end, gap.end + 0.08)), attack >= early + 7 {
                result.start = gap.end
                result.basis.append("onset_after_isolated_sound")
            }
        }
        if let trailing = groups.last(where: {
            $0.end >= end - tolerance && $0.start < end - 0.03 && $0.start > result.start + 0.03
        }) {
            result.end = min(end, trailing.start + 0.02)
            result.basis.append("measured_trailing_pause")
        }
        return result
    }

    func description(raw: [SystemTranscriber.Word], page: Range<Int>? = nil) -> [String: Any] {
        let ids = page ?? raw.indices
        return ["adjustments": adjustments.filter { ids.contains($0.index) }.map {
            ["i": $0.index, "recognizerStart": raw[$0.index].start, "recognizerEnd": raw[$0.index].end,
             "start": $0.start, "end": $0.end, "basis": $0.basis] as [String: Any]
        }, "breakBeforeWords": breakBeforeWords.filter(ids.contains).sorted(),
         "editedJoins": editedJoins.keys.filter(ids.contains).sorted().map { index in
             ["beforeWord": index, "skippedSourceSeconds": SpeechEditAnalysis.round(editedJoins[index] ?? 0)] as [String: Any]
         },
         "unresolvedCrossingWords": unresolvedWords.filter(ids.contains),
         "mostlyLowEnergyWords": lowEnergyWords.filter(ids.contains)]
    }

    func windowedSummary(in wordRange: ClosedRange<Int>?) -> [String: Any] {
        guard let wordRange else {
            return ["breakBeforeWords": [] as [Int],
                    "unresolvedCrossingWords": [] as [Int],
                    "mostlyLowEnergyWords": [] as [Int]]
        }
        return [
            "breakBeforeWords": breakBeforeWords.filter(wordRange.contains).sorted(),
            "unresolvedCrossingWords": unresolvedWords.filter(wordRange.contains),
            "mostlyLowEnergyWords": lowEnergyWords.filter(wordRange.contains),
        ]
    }
}

extension SpeechEditAnalysis {
    /// Pages share the same transcript and retain global word indices.
    func captionPage(fromWord raw: Any?, frameRate: Int) throws -> [String: Any] {
        let count = transcript.words.count
        var page = 0..<count
        if let raw {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue >= 0,
                  value.doubleValue < Double(max(count, 1)), value.doubleValue.rounded() == value.doubleValue else {
                throw AnalysisError(message: "fromWord must be a valid token index. Start with 0 and follow nextWord.")
            }
            page = value.intValue..<min(count, value.intValue + 180)
        }
        func r(_ t: Double) -> Double { (t * 100).rounded() / 100 }
        var result: [String: Any] = [
            "analysisId": id, "wordCount": transcript.words.count,
            "videoFrameRate": frameRate,
            "subtitleAlignment": subtitleAlignment.description(raw: transcript.words, page: page),
            "phrases": transcript.segments.filter { $0.firstWord < page.upperBound && $0.lastWord >= page.lowerBound }.map {
                ["start": r($0.start), "end": r($0.end), "text": $0.text, "from": $0.firstWord, "to": $0.lastWord] as [String: Any]
            },
            "words": page.map { index in
                let word = transcript.words[index]
                var row: [String: Any] = ["i": index, "s": r(word.start), "e": r(word.end), "t": word.text]
                let aligned = subtitleAlignment.words[index]
                if aligned.start != word.start { row["captionStart"] = r(aligned.start) }
                if aligned.end != word.end { row["captionEnd"] = r(aligned.end) }
                let caption = subtitleAlignment.captionWording[index]
                if caption != (word.displayText ?? word.text) {
                    row["captionText"] = caption.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return row
            },
            "next": "Follow nextWord with fromWord. Split at subtitleAlignment.breakBeforeWords. At editedJoins, split independent thoughts even if the intervening take was cut out. Skipped source seconds are not a caption offset. Submit all global from/to ranges together via subtitles_set_from_words. Translate captionText when present, otherwise t. Preserve spoken phrasing. Only supply text to correct recognition errors or restore meaningful interjections (also set keepInterjection=true for a standalone answer or exclamation). Check onsetReview.",
        ]
        if page.upperBound < count { result["nextWord"] = page.upperBound }
        return result
    }
}
