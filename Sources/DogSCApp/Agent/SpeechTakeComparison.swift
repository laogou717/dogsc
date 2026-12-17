import Foundation

/// Compare the openings of nearby attempts even when the recognizer
/// spells names differently or a speaker inserts a few words. Return
/// original unit ranges for review, never an inferred deletion range.
struct SpeechTakeComparison: Sendable {
    private struct Attempt {
        let unit: Int
        let source: UUID
        let tokens: [String]
        let vocabulary: Set<String>
    }

    private struct Pair: Sendable {
        let earlier: Int
        let later: Int
    }
    private let pairs: [Pair]

    init(units: [SpeechEditAnalysis.Unit], words: [SystemTranscriber.Word],
         wording: [String], regions: [SpeechEditAnalysis.Region]) throws {
        var recent: [Attempt] = []
        var matches: [Pair] = []
        for (index, unit) in units.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            let start = words[unit.from].start
            guard let region = regions.first(where: {
                $0.audible && start >= $0.start - 0.000_01 && words[unit.to].end <= $0.end + 0.000_01
            }) else { continue }
            let tokens = Self.tokens(wording[unit.from...unit.to])
            guard tokens.count >= 6 else { continue }
            let attempt = Attempt(unit: index, source: region.speechSourceID, tokens: tokens, vocabulary: Set(tokens))
            guard attempt.vocabulary.count >= 5 else { continue }
            recent.removeAll { start - words[units[$0.unit].from].start > SpeechRepeatEvidence.searchWindow }
            for previous in recent.reversed() where previous.source == attempt.source {
                guard previous.vocabulary.intersection(attempt.vocabulary).count >= 5,
                      Self.similar(previous.tokens, attempt.tokens) else { continue }
                matches.append(Pair(earlier: previous.unit, later: index))
            }
            recent.append(attempt)
            if recent.count > 24 { recent.removeFirst() }
        }
        pairs = matches
    }

    // A long product name shouldn't count as a dozen matching words.
    // Keep Han characters independent of how ASR grouped its tokens.
    private static func tokens(_ parts: ArraySlice<String>) -> [String] {
        var result: [String] = []
        for part in parts {
            var latin = ""
            for c in part.lowercased() {
                if c.isASCII && (c.isLetter || c.isNumber) {
                    latin.append(c)
                } else {
                    if !latin.isEmpty { result.append(latin); latin = "" }
                    if c.isLetter || c.isNumber { result.append(String(c)) }
                }
            }
            if !latin.isEmpty { result.append(latin) }
            if result.count >= 32 { break }
        }
        return Array(result.prefix(32))
    }

    /// Bounded longest common subsequence. An abandoned opening may
    /// have no ending at all. Don't reward a shared phrase far inside
    /// otherwise unrelated sentences.
    private static func similar(_ a: [String], _ b: [String]) -> Bool {
        let length = min(a.count, b.count)
        guard a.prefix(4).contains(where: { b.prefix(4).contains($0) }) else { return false }
        let limit = length + min(4, length / 3)
        var row = [Int](repeating: 0, count: min(b.count, limit) + 1)
        for token in a.prefix(limit) {
            var previous = 0
            for j in 1..<row.count {
                let above = row[j]
                row[j] = token == b[j - 1] ? previous + 1 : max(above, row[j - 1])
                previous = above
            }
        }
        let count = row[row.count - 1]
        return count >= 6 && count * 100 >= (length < 10 ? 80 : 68) * length
    }

    /// Link each attempt to the nearest one still present. With three
    /// starts, discarding the middle one must not hide the remaining pair.
    func review(units: [SpeechEditAnalysis.Unit], words: [SystemTranscriber.Word],
                from: Double, to: Double, removed: Set<Int> = []) -> [[String: Any]] {
        func visible(_ unit: SpeechEditAnalysis.Unit) -> Bool {
            words[unit.from].start < to && words[unit.to].end > from
        }
        func kept(_ unit: SpeechEditAnalysis.Unit) -> Bool {
            removed.isEmpty || !(unit.from...unit.to).contains { removed.contains($0) }
        }
        func describe(_ unit: SpeechEditAnalysis.Unit) -> [String: Any] {
            ["from": unit.from, "to": unit.to, "text": unit.text,
             "start": SpeechEditAnalysis.round(words[unit.from].start),
             "end": SpeechEditAnalysis.round(words[unit.to].end)]
        }
        var result: [[String: Any]] = []
        var last: Int?
        for pair in pairs where pair.later != last {
            let a = units[pair.earlier], b = units[pair.later]
            guard kept(a), kept(b) else { continue }
            last = pair.later
            guard visible(a) || visible(b) else { continue }
            result.append(["earlier": describe(a), "later": describe(b)])
        }
        return result
    }
}
