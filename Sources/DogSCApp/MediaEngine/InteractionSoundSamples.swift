import Foundation
import RecorderCore

enum InteractionSoundChannel: CaseIterable, Sendable {
    case motion, click, typing

    func volume(in mix: InteractionSoundMix) -> Double {
        switch self {
        case .motion: mix.motionVolume
        case .click: mix.clickVolume
        case .typing: mix.typingVolume
        }
    }
}

/// Only the voice and timing belong to the prepared media. Project faders
/// are applied later, so a live volume drag never has to rebuild any samples.
enum InteractionVoice: Codable, Equatable, Sendable {
    case push(InteractionSoundMix.Motion)
    case release(InteractionSoundMix.Motion)
    case click(InteractionSoundMix.Click)
    case typing(InteractionSoundMix.Typing)

    var channel: InteractionSoundChannel {
        switch self {
        case .push, .release: .motion
        case .click: .click
        case .typing: .typing
        }
    }

    struct Take: Sendable {
        let pcm: [Int16]
        let leadFrames: Int
    }

    func take(at time: Double) -> Take? {
        let takes: [Take]
        switch self {
        case .push(.original): return Self.push
        case .release(.original): return Self.slide
        case .push(.bass): return Self.bassPush.first
        case .release(.bass): return Self.bassReturn.first
        case .click(.quiet): takes = Self.quiet
        case .click(.crisp): takes = Self.crisp
        case .click(.trackpad): takes = Self.trackpad
        case .typing(.felt): takes = Self.felt
        case .typing(.walnut): takes = Self.walnut
        case .typing(.laptop): takes = Self.laptop
        case .typing(.typewriter): takes = Self.typewriter
        }
        // Stable across playback, export and muting a neighbouring event.
        guard !takes.isEmpty, time.isFinite, time >= 0 else { return nil }
        let phase = (time * 1_000).rounded() * 0.61803398875
        guard phase.isFinite else { return nil }
        return takes[Int(phase.truncatingRemainder(dividingBy: 1) * Double(takes.count))]
    }

    private static func original(_ gesture: MotionSoundPalette.Gesture) -> Take? {
        guard let pcm = MotionSoundPalette.sample(named: gesture.rawValue + ".soft") else { return nil }
        return Take(pcm: pcm, leadFrames: Int((gesture.lead * Double(MotionSoundScore.rate)).rounded()))
    }
    private static let push = original(.push)
    private static let slide = original(.slide)

    static let felt = bank("FeltKeys", frames: 4392, count: 8, mono: true)

    // Approved Sound takes. Each bank is a series of equal-length stereo
    // 24 kHz Int16LE one-shots, matched by K-weighted energy within its family.
    private static let walnut = bank("Walnut", frames: 4800, count: 4)
    private static let laptop = bank("Laptop", frames: 3816, count: 3)
    private static let typewriter = bank("Typewriter", frames: 4728, count: 3)
    private static let quiet = bank("QuietSwitch", frames: 3192, count: 2)
    private static let crisp = bank("CrispSwitch", frames: 2736, count: 2)
    private static let trackpad = bank("Trackpad", frames: 3600, count: 2)
    // Align the strongest 41 ms of air to the movement centre, rather
    // than the loudest individual waveform sample.
    private static let bassPush = bank("BassPush", frames: 21502, count: 1, centre: 12363)
    private static let bassReturn = bank("BassReturn", frames: 15684, count: 1, centre: 6688)

    private static func bank(_ name: String, frames: Int, count: Int, mono: Bool = false, centre: Int? = nil) -> [Take] {
        let folder = mono ? "Support/Soundtrack" : "Support/Soundtrack/Interaction"
        let length = frames * (mono ? 1 : 2)
        var url = Bundle.main.url(forResource: name, withExtension: "pcm", subdirectory: folder)
        #if DEBUG
        if url == nil {
            url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/\(folder)/\(name).pcm")
        }
        #endif
        guard MotionSoundScore.rate == 24_000, let url, let data = try? Data(contentsOf: url),
              data.count == length * count * MemoryLayout<Int16>.size else { return [] }
        return data.withUnsafeBytes { bytes in
            let interleaved = bytes.bindMemory(to: Int16.self)
            return (0..<count).map { index in
                let first = index * length
                var pcm: [Int16] = []
                pcm.reserveCapacity(frames * 2)
                for raw in interleaved[first..<(first + length)] {
                    let value = Int16(littleEndian: raw)
                    pcm.append(value)
                    if mono { pcm.append(value) }
                }
                let peak = centre ?? ((pcm.indices.max { pcm[$0].magnitude < pcm[$1].magnitude } ?? 0) / 2)
                return Take(pcm: pcm, leadFrames: peak)
            }
        }
    }
}
