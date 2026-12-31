import AVFoundation
import Accelerate
import Foundation
import Speech

enum SystemTranscriber {
    struct Word: Sendable {
        let start: Double
        let end: Double
        let text: String
        var displayText: String? = nil
    }

    struct Segment: Sendable {
        let start: Double
        let end: Double
        let text: String
        let firstWord: Int
        let lastWord: Int
    }

    struct Transcript: Sendable {
        let words: [Word]
        let segments: [Segment]
    }

    struct TranscriberError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func canPrepareLocally(_ identifier: String) async -> Bool {
        guard #available(macOS 26, *),
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier))
        else { return false }
        return await SpeechTranscriber.installedLocales.contains(locale)
    }

    static func transcribe(url: URL, localeIdentifier: String?) async throws -> Transcript {
        guard #available(macOS 26, *) else {
            throw TranscriberError(message: "System transcription needs macOS 26 or later.")
        }
        return try await transcribeWithAnalyzer(url: url, localeIdentifier: localeIdentifier)
    }

    @available(macOS 26, *)
    private static func transcribeWithAnalyzer(url: URL, localeIdentifier: String?) async throws -> Transcript {
        let requested = Locale(identifier: localeIdentifier ?? Locale.preferredLanguages.first ?? "zh-CN")
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TranscriberError(message: "The system recognizer does not support \(requested.identifier).")
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: url)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> Transcript in
            var words: [Word] = []
            var segments: [Segment] = []
            for try await result in transcriber.results where result.isFinal {
                let first = words.count
                var separator = first == 0 ? "" : " "
                for run in result.text.runs {
                    let literal = String(result.text[run.range].characters)
                    let text = literal.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let range = run.audioTimeRange, !text.isEmpty else {
                        if literal.allSatisfy({ $0.isWhitespace || $0.isPunctuation }) {
                            separator += literal
                        }
                        continue
                    }
                    let start = range.start.seconds, end = range.end.seconds
                    guard start.isFinite, end.isFinite, end >= start else { continue }
                    words.append(Word(start: start, end: max(end, start + 0.02), text: text,
                                      displayText: separator + literal))
                    separator = ""
                }
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if words.count > first {
                    segments.append(Segment(start: words[first].start, end: words[words.count - 1].end,
                                            text: text, firstWord: first, lastWord: words.count - 1))
                } else {
                    let start = result.range.start.seconds, end = result.range.end.seconds
                    guard start.isFinite, end.isFinite, end > start else { continue }
                    words.append(Word(start: start, end: end, text: text,
                                      displayText: (first == 0 ? "" : " ") + text))
                    segments.append(Segment(start: start, end: end, text: text,
                                            firstWord: words.count - 1, lastWord: words.count - 1))
                }
            }
            return Transcript(words: words, segments: segments)
        }
        defer { collector.cancel() }
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            return try await collector.value
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}

struct SpeechActivity: Sendable {
    var levels: [Float] = []
    var threshold: Float = -50
    var frameDuration: Double = 0.01
    var duration: Double = 0

    static func measure(url: URL) throws -> SpeechActivity {
        let reader = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let hop = AVAudioFrameCount(max(reader.processingFormat.sampleRate / 100, 1))
        var levels: [Float] = []
        guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: hop * 200) else {
            return SpeechActivity()
        }
        while reader.framePosition < reader.length {
            try Task.checkCancellation()
            try reader.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(hop) * 200, reader.length - reader.framePosition)))
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            let channelCount = Int(buffer.format.channelCount)
            var frame = 0
            while frame < Int(buffer.frameLength) {
                let end = min(frame + Int(hop), Int(buffer.frameLength))
                var sum: Float = 0
                for c in 0..<channelCount {
                    var channelSum: Float = 0
                    vDSP_svesq(channels[c].advanced(by: frame), 1, &channelSum, vDSP_Length(end - frame))
                    sum += channelSum
                }
                let rms = sqrt(sum / Float(max((end - frame) * channelCount, 1)))
                levels.append(20 * log10(max(rms, 1e-6)))
                frame = end
            }
        }
        guard !levels.isEmpty else { return SpeechActivity() }
        let all = levels
        let sorted = levels.sorted()
        let floor = sorted[Int(Double(sorted.count - 1) * 0.15)]
        let loud = sorted[Int(Double(sorted.count - 1) * 0.9)]
        let threshold = max(floor + 12, floor + (loud - floor) * 0.3, -50)
        return SpeechActivity(levels: all, threshold: threshold,
                              frameDuration: Double(hop) / reader.processingFormat.sampleRate,
                              duration: Double(reader.length) / reader.processingFormat.sampleRate)
    }
}
