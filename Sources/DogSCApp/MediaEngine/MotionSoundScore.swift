import CryptoKit
import Foundation

/// A score lives on the motion's source clock. Both players use the same
/// mastered PCM samples; the timeline applies the instance gain and trim.
struct MotionSoundScore: Equatable {
    enum Voice: String, Codable, CaseIterable {
        case air, tap, step, settle, mark

        /// Duration, body pitch, pitch glide, filtered noise and peak amplitude.
        var settings: (length: Double, hz: Double, glide: Double, air: Double, peak: Double) {
            switch self {
            case .air:    (0.23, 235, 80, 1.1, 0.145)
            case .tap:    (0.095, 425, 90, 0.24, 0.16)
            case .step:   (0.105, 550, 65, 0.12, 0.14)
            case .settle: (0.18, 220, 155, 0.16, 0.175)
            case .mark:   (0.20, 590, -34, 0.06, 0.15)
            }
        }
    }

    struct Cue: Codable, Equatable {
        let at: Double
        let type: String
        let volume: Double
        let rate: Double?
    }

    let cues: [Cue]
    /// Interleaved stereo PCM. An authored WAV takes priority over a palette voice.
    let customSamples: [String: [Int16]]
    let paletteNames: Set<String>
    static let rate = 24_000
    // Leave headroom on the existing 0–100% placement fader.
    static let defaultVolume = 0.65

    static func jsonRange(id: String, in html: String) throws -> Range<String.Index>? {
        let pattern = #"<script\b[^>]*\bid\s*=\s*["']"# + NSRegularExpression.escapedPattern(for: id) + #"["'][^>]*>([\s\S]*?)</script\s*>"#
        let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        guard let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) else { return nil }
        return Range(match.range(at: 1), in: html)
    }

    private static func invalid(_ message: String) -> NSError {
        NSError(domain: "DogSC.Sound", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func readCues(in html: String) throws -> [Cue] {
        guard let range = try jsonRange(id: "dogsc-sound", in: html) else { return [] }
        let cues = try JSONDecoder().decode([Cue].self, from: Data(html[range].utf8))
        guard cues.count <= 1024, cues.allSatisfy({ $0.at.isFinite && (0...3600).contains($0.at)
            && $0.volume.isFinite && (0...1.5).contains($0.volume)
            && (0.75...1.25).contains($0.rate ?? 1) }) else {
            throw NSError(domain: "DogSC.Sound", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Invalid dogsc-sound score. Use local seconds within one hour, volume 0–1.5 and optional rate 0.75–1.25."])
        }
        return cues
    }

    static func read(in html: String) throws -> Self? {
        let cues = try readCues(in: html)
        guard !cues.isEmpty else { return nil }
        var custom: [String: [Int16]] = [:]
        let names = Set(cues.map(\.type))
        if let range = try jsonRange(id: "dogsc-samples", in: html) {
            let bank = try JSONDecoder().decode([String: String].self, from: Data(html[range].utf8))
            for name in names {
                if let uri = bank[name] { custom[name] = try decodeWAV(uri) }
            }
        }
        var palette = Set<String>()
        for name in names where custom[name] == nil && Voice(rawValue: name) == nil {
            guard let sample = MotionSoundPalette.sample(named: name) else {
                throw invalid("Unknown sample '\(String(name.prefix(64)))'. Use a built-in voice or supply its WAV in dogsc-samples.")
            }
            custom[name] = sample
            palette.insert(name)
        }
        return Self(cues: cues, customSamples: custom, paletteNames: palette)
    }

    /// Accept PCM WAV chunks in any order, including optional metadata.
    private static func decodeWAV(_ uri: String) throws -> [Int16] {
        let prefix = "data:audio/wav;base64,"
        let error = invalid("Embedded samples must be mono or stereo, 24 kHz 16-bit PCM WAV.")
        guard uri.hasPrefix(prefix), let data = Data(base64Encoded: String(uri.dropFirst(prefix.count))),
              data.count >= 44 else { throw error }
        func label(_ i: Int) -> String { String(decoding: data[i..<(i + 4)], as: UTF8.self) }
        func u16(_ i: Int) -> Int { Int(data[i]) | (Int(data[i + 1]) << 8) }
        func u32(_ i: Int) -> Int { u16(i) | (u16(i + 2) << 16) }
        guard label(0) == "RIFF", label(8) == "WAVE" else { throw error }
        var channels = 0, i = 12
        var payload: Range<Int>?
        while i + 8 <= data.count {
            let length = u32(i + 4), start = i + 8, end = start + length
            guard end <= data.count else { throw error }
            switch label(i) {
            case "fmt ":
                guard length >= 16, u16(start) == 1, u32(start + 4) == rate, u16(start + 14) == 16 else { throw error }
                channels = u16(start + 2)
            case "data": payload = start..<end
            default: break
            }
            i = end + length % 2
        }
        guard (1...2).contains(channels), let payload, !payload.isEmpty,
              payload.count.isMultiple(of: channels * 2) else { throw error }
        var stereo: [Int16] = []
        stereo.reserveCapacity(payload.count / channels)
        for i in stride(from: payload.lowerBound, to: payload.upperBound, by: 2) {
            let sample = Int16(bitPattern: UInt16(u16(i)))
            stereo.append(sample)
            if channels == 1 { stereo.append(sample) }
        }
        return stereo
    }

    private static let samples: [Voice: [Int16]] = Dictionary(uniqueKeysWithValues: Voice.allCases.map { voice in
        let s = voice.settings
        let count = Int(s.length * Double(rate))
        var samples = [Double](repeating: 0, count: count)
        var phase = 0.0, noise = 0.0
        var seed: UInt32 = 1977
        for i in samples.indices {
            let t = Double(i) / Double(rate), u = t / s.length
            seed = seed &* 1_664_525 &+ 1_013_904_223
            noise += 0.13 * (Double(seed) / Double(UInt32.max) * 2 - 1 - noise)
            phase += 2 * .pi * (s.hz + s.glide * exp(-t / 0.025)) / Double(rate)
            let attack = min(t / (voice == .air ? 0.055 : 0.006), 1)
            let tail = min((s.length - t) / 0.015, 1)
            let env = sin(attack * .pi / 2) * tail * exp(-u * (voice == .air ? 2.4 : 5.5))
            let body = sin(phase) + 0.21 * sin(phase * 1.51) + 0.07 * sin(phase * 2.03)
            samples[i] = env * (body * (voice == .air ? 0.14 : 0.78) + noise * s.air)
        }
        let scale = (s.peak / defaultVolume) * Double(Int16.max) / max(samples.map(abs).max() ?? 1, 0.001)
        return (voice, samples.map { Int16(($0 * scale).rounded()) })
    })

    /// Keep only used voices in the offline player. Never send sample data
    /// back through the authored-page editing path.
    var browserBank: String {
        var bank = [String: String]()
        for name in Set(cues.map(\.type)) {
            if paletteNames.contains(name), let pcm = customSamples[name] {
                bank[name] = pcm.withUnsafeBytes { Data($0).base64EncodedString() }
            } else if customSamples[name] == nil, let voice = Voice(rawValue: name), let mono = Self.samples[voice] {
                bank[name] = mono.flatMap { [$0, $0] }.withUnsafeBytes { Data($0).base64EncodedString() }
            }
        }
        let data = try! JSONEncoder().encode(bank)
        return String(decoding: data, as: UTF8.self)
    }

    /// Fractional frame index in interleaved mono or stereo PCM. Keep pitches
    /// and channel alignment identical in the score and standalone effects.
    static func frame(in pcm: [Int16], at x: Double, channels: Int) -> (Float, Float) {
        let base = min(Int(x) * channels, pcm.count - channels)
        let next = min(base + channels, pcm.count - channels)
        let f = Float(x - floor(x))
        func sample(_ c: Int) -> Float {
            let a = Float(pcm[base + c]), b = Float(pcm[next + c])
            return a + (b - a) * f
        }
        let left = sample(0)
        return (left, channels == 1 ? left : sample(1))
    }

    /// Length counts interleaved Int16 samples, not frames.
    static func wavHeader(length: Int, channels: Int) -> Data {
        var data = Data()
        func label(_ s: String) { data.append(contentsOf: s.utf8) }
        func write<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
        label("RIFF"); write(UInt32(36 + length * 2)); label("WAVEfmt "); write(UInt32(16))
        write(UInt16(1)); write(UInt16(channels)); write(UInt32(Self.rate)); write(UInt32(2 * channels * Self.rate))
        write(UInt16(2 * channels)); write(UInt16(16)); label("data"); write(UInt32(length * 2))
        return data
    }

    func file(in package: URL) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var digest = SHA256()
        digest.update(data: try encoder.encode(cues))
        for name in customSamples.keys.sorted() {
            digest.update(data: Data(name.utf8))
            customSamples[name]!.withUnsafeBytes { digest.update(bufferPointer: $0) }
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let folder = package.appendingPathComponent("Inserted/TemplateSounds", isDirectory: true)
        let url = folder.appendingPathComponent("v1-" + hash + ".wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let channels = customSamples.isEmpty ? 1 : 2
        var bank = customSamples
        for name in Set(cues.map(\.type)) where bank[name] == nil {
            guard let voice = Voice(rawValue: name), let mono = Self.samples[voice] else { throw Self.invalid("Missing sample: " + name) }
            bank[name] = channels == 1 ? mono : mono.flatMap { [$0, $0] }
        }
        let events = cues.map { cue in
            let pcm = bank[cue.type]!, speed = cue.rate ?? 1
            let start = Int((cue.at * Double(Self.rate)).rounded()) * channels
            let frames = Int(ceil(Double(pcm.count / channels) / speed))
            return (start: start, end: start + frames * channels, pcm: pcm, speed: speed, gain: Float(cue.volume))
        }
        let length = events.map(\.end).max() ?? 0
        var data = Self.wavHeader(length: length, channels: channels)
        // Mix bounded blocks so a late cue does not allocate a second long Float buffer.
        for start in stride(from: 0, to: length, by: 8192) {
            let end = min(start + 8192, length)
            var block = [Float](repeating: 0, count: end - start)
            for event in events where event.start < end && event.end > start {
                let span = max(start, event.start)..<min(end, event.end)
                if event.speed == 1 {
                    for i in span { block[i - start] += Float(event.pcm[i - event.start]) * event.gain }
                    continue
                }
                // Interpolate by frame, keeping stereo pairs in phase. Avoid making
                // an entire new copy of the sample for each speed variation.
                for i in stride(from: span.lowerBound, to: span.upperBound, by: channels) {
                    let x = Double((i - event.start) / channels) * event.speed
                    let (l, r) = Self.frame(in: event.pcm, at: x, channels: channels)
                    block[i - start] += l * event.gain
                    if channels == 2 { block[i + 1 - start] += r * event.gain }
                }
            }
            let pcm = block.map { Int16(clamping: Int($0.rounded())).littleEndian }
            pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
        return url
    }
}
