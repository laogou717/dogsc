import AVFoundation
import Observation
import RecorderCore

/// The candidate in an open chooser is never written to the project. In
/// particular, previewing a different sound must not enable its channel.
enum InteractionSoundChoice: Hashable, Sendable {
    case motion(InteractionSoundMix.Motion)
    case click(InteractionSoundMix.Click)
    case typing(InteractionSoundMix.Typing)

    var channel: InteractionSoundChannel {
        switch self {
        case .motion: .motion
        case .click: .click
        case .typing: .typing
        }
    }

    func applying(to mix: InteractionSoundMix) -> InteractionSoundMix {
        var result = mix
        switch self {
        case .motion(let voice): result.motion = voice
        case .click(let voice): result.click = voice
        case .typing(let voice): result.typing = voice
        }
        return result
    }
}

/// Deliberate short examples, kept off the project's clock. The same one-shot
/// renderer, accent strengths and faders also feed playback and export.
extension InteractionSoundChannel {
    var choices: [InteractionSoundChoice] {
        switch self {
        case .motion: InteractionSoundMix.Motion.allCases.map(InteractionSoundChoice.motion)
        case .click: InteractionSoundMix.Click.allCases.map(InteractionSoundChoice.click)
        case .typing: InteractionSoundMix.Typing.allCases.map(InteractionSoundChoice.typing)
        }
    }

    func choice(in mix: InteractionSoundMix) -> InteractionSoundChoice {
        switch self {
        case .motion: .motion(mix.motion)
        case .click: .click(mix.click)
        case .typing: .typing(mix.typing)
        }
    }

    fileprivate func auditionPCM(_ mix: InteractionSoundMix) throws -> [Int16] {
        let cues: [InteractionSoundPlan.Cue]
        switch self {
        case .motion:
            let level = 0.38 + log(1.6)
            cues = [.init(time: 0.54, voice: .push(mix.motion), level: level),
                    .init(time: 1.48, voice: .release(mix.motion), level: level)]
        case .click:
            cues = [.click(mix.click, at: 0.10, repeated: false),
                    .click(mix.click, at: 0.62, repeated: false),
                    .click(mix.click, at: 0.81, repeated: true)]
        case .typing:
            cues = [0.10, 0.23, 0.34, 0.49, 0.65, 1.03, 1.15, 1.32].map { .stroke(mix.typing, at: $0) }
        }
        var renderer = try InteractionSoundRenderer(cues: cues, duration: 3)
        guard let frames = renderer.events.map(\.end).max(), frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        var samples = [Int16](repeating: 0, count: frames * 2)
        _ = renderer.render(start: 0, end: frames, into: &samples)
        return samples
    }
}

struct InteractionAuditionSample: Sendable {
    let choice: InteractionSoundChoice
    let data: Data
    let peaks: [Double]

    init(_ choice: InteractionSoundChoice) throws {
        self.choice = choice
        let pcm = try choice.channel.auditionPCM(choice.applying(to: .init()))
        // A whoosh can have several hundred ms of quiet lead before its
        // accent. Trim only the audition, keeping 35 ms before the attack.
        let rate = Int(MotionSoundScore.rate)
        let window = rate / 100 * 2
        var energy: [Double] = []
        for start in stride(from: 0, to: pcm.count, by: window) {
            var sum = 0.0
            for sample in pcm[start..<min(start + window, pcm.count)] {
                sum += Double(sample) * Double(sample)
            }
            energy.append(sum)
        }
        let threshold = (energy.max() ?? 0) * 0.04 * 0.04
        let attack = (energy.firstIndex { $0 > threshold } ?? 0) * window
        let offset = max(0, attack - rate * 35 / 1_000 * 2)
        var samples = Array(pcm.dropFirst(offset))
        let fade = min(rate * 7 / 1_000, samples.count / 2)
        for i in 0..<(fade * 2) {
            samples[i] = Int16(Int(samples[i]) * (i / 2) / fade)
        }
        var wav = MotionSoundScore.wavHeader(length: samples.count, channels: 2)
        samples.withUnsafeBytes { wav.append(contentsOf: $0) }
        data = wav
        var columns = [Double](repeating: 0, count: 160)
        for (i, sample) in samples.enumerated() {
            let bin = i * columns.count / samples.count
            columns[bin] = max(columns[bin], Double(sample.magnitude) / 32768)
        }
        peaks = columns
    }
}

/// Nine short clips at most. Generation never runs during SwiftUI layout.
actor InteractionAuditionLibrary {
    static let shared = InteractionAuditionLibrary()
    private var cache: [InteractionSoundChoice: InteractionAuditionSample] = [:]

    func sample(for choice: InteractionSoundChoice) throws -> InteractionAuditionSample {
        if let cached = cache[choice] { return cached }
        try Task.checkCancellation()
        let sample = try InteractionAuditionSample(choice)
        cache[choice] = sample
        return sample
    }
}

@MainActor @Observable
final class InteractionSoundAudition: NSObject, AVAudioPlayerDelegate {
    private(set) var choice: InteractionSoundChoice?
    var channel: InteractionSoundChannel? { choice?.channel }
    private(set) var owner: UUID?
    private(set) var isHover = false
    var progress: Double {
        guard let player, player.duration > 0 else { return 0 }
        return min(1, max(0, player.currentTime / player.duration))
    }
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var gain: Float = 0
    @ObservationIgnored private weak var monitor: EditorPlaybackController?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var requested: InteractionSoundChoice?
    @ObservationIgnored private var latestMix = InteractionSoundMix()
    @ObservationIgnored private let startPlayback: (AVAudioPlayer) -> Bool

    init(startPlayback: @escaping (AVAudioPlayer) -> Bool = { $0.play() }) {
        self.startPlayback = startPlayback
        super.init()
    }

    /// The delayed start belongs to the same player as the active sound so
    /// starting transport, recording or dismissing the menu cancels both.
    func request(_ next: InteractionSoundChoice, mix: InteractionSoundMix, monitor: EditorPlaybackController,
                 owner id: UUID, hover: Bool, onError: @escaping (String) -> Void) {
        guard !monitor.voiceover.isActive, next.channel.volume(in: mix) > 0 else { return }
        guard monitor.monitorLevel > 0 else {
            if !hover { onError(appLocalized("监视器已静音，调高监视器音量后可试听。")) }
            return
        }
        if hover {
            guard !monitor.isPlaying, !monitor.scrubIsActive, MediaAudition.shared.playingPath == nil else { return }
        } else {
            if monitor.isPlaying { monitor.pause() }
            MediaAudition.shared.stop()
        }
        stop(fading: true)
        self.owner = id
        requested = next
        self.monitor = monitor
        isHover = hover
        latestMix = mix
        pending = Task { @MainActor [weak self, weak monitor] in
            do {
                if hover { try await Task.sleep(for: .milliseconds(180)) }
                let sample = try await InteractionAuditionLibrary.shared.sample(for: next)
                try Task.checkCancellation()
                guard let self, let monitor, self.owner == id else { return }
                self.pending = nil
                guard !monitor.isPlaying, !monitor.scrubIsActive, !monitor.voiceover.isActive,
                      monitor.monitorLevel > 0, next.channel.volume(in: self.latestMix) > 0,
                      MediaAudition.shared.playingPath == nil else { self.stop(); return }
                try self.play(sample, mix: self.latestMix)
            } catch {
                guard !Task.isCancelled, let self, self.owner == id else { return }
                self.stop()
                if !hover { onError(appLocalized("无法试听这段音效。")) }
            }
        }
    }

    func dismiss(owner id: UUID, leaving row: InteractionSoundChoice? = nil) {
        guard owner == id else { return }
        // SwiftUI can deliver a neighbour's enter before this row's exit.
        if let row, !isHover || requested != row { return }
        stop(fading: true)
    }

    private func play(_ sample: InteractionAuditionSample, mix: InteractionSoundMix) throws {
        let player = try AVAudioPlayer(data: sample.data)
        self.player = player
        self.choice = sample.choice
        player.delegate = self
        update(mix)
        guard startPlayback(player) else { throw CocoaError(.fileReadUnknown) }
    }

    func update(_ mix: InteractionSoundMix) {
        latestMix = mix
        guard let channel, let monitor else { return }
        gain = Float(channel.volume(in: mix))
        updateMonitor(monitor)
    }

    func belongs(to controller: EditorPlaybackController) -> Bool { monitor === controller }

    func updateMonitor(_ controller: EditorPlaybackController) {
        guard monitor === controller else { return }
        player?.volume = gain * controller.monitorLevel
    }

    func stop(fading: Bool = false) {
        pending?.cancel()
        pending = nil
        requested = nil
        player?.delegate = nil
        if fading, let outgoing = player, outgoing.isPlaying {
            outgoing.setVolume(0, fadeDuration: 0.022)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(26))
                outgoing.stop()
            }
        } else {
            player?.stop()
        }
        player = nil
        monitor = nil
        choice = nil
        owner = nil
        isHover = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, ObjectIdentifier(current) == id else { return }
            self.stop()
        }
    }
}
