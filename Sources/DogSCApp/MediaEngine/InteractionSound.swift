import AVFoundation
import RecorderCore

/// Only structural edits invalidate the event timing. The volume remains
/// a live fader, independent of the original microphone and system sound.
struct InteractionSoundPlan: Equatable, Sendable {
    struct Cue: Equatable, Codable, Sendable {
        enum Kind: String, Sendable { case push, release, click, typing }

        let time: Double
        let voice: InteractionVoice
        let level: Double
        // Negative at a cut: trim the lead-in instead of delaying the impact.
        let startFrame: Int

        init(time: Double, voice: InteractionVoice, level: Double) {
            self.time = time
            self.voice = voice
            self.level = level
            let lead = voice.take(at: time)?.leadFrames ?? 0
            startFrame = Int((time * Double(MotionSoundScore.rate)).rounded()) - lead
        }

        var kind: Kind {
            switch voice {
            case .push: .push
            case .release: .release
            case .click: .click
            case .typing: .typing
            }
        }

        static func stroke(_ style: InteractionSoundMix.Typing, at time: Double) -> Self {
            let level: Double
            if style == .felt {
                level = InteractionSoundMix.feltStrokeGain
            } else {
                // A small independent variation keeps repeated notes natural.
                let phase = (time * 1_000).rounded() * 0.41421356237
                level = 0.87 + 0.26 * phase.truncatingRemainder(dividingBy: 1)
            }
            return Self(time: time, voice: .typing(style), level: level)
        }

        static func click(_ style: InteractionSoundMix.Click, at time: Double, repeated: Bool) -> Self {
            Self(time: time, voice: .click(style), level: repeated ? 0.30 / 0.52 : 1)
        }

        var onset: Double { Double(max(0, startFrame)) / Double(MotionSoundScore.rate) }
        var samples: [Int16]? { voice.take(at: time)?.pcm }
    }

    private var zooms: [ZoomAnimationClip] = []
    private var spatial: [ScreenMotionClip] = []
    private var motion: InteractionSoundMix.Motion?
    private var clicks: InteractionSoundMix.Click?
    private var typing: InteractionSoundMix.Typing?
    private var silentKeys: Set<KeyboardMarker.ID> = []

    init() {}

    init(project: RecorderProject) {
        if project.audio.motionSounds {
            // Framing, lens and texture edits must leave the live player
            // alone. A split push still uses focus equality to rejoin its
            // pieces, so retain focus on grouped moves.
            zooms = project.zoomAnimations.compactMap { clip in
                guard clip.target == .recording else { return nil }
                var move = clip
                move.textureOverride = nil
                move.lensOverride = nil
                if clip.movementGroupID == nil { move.focus = .init(x: 0.5, y: 0.5) }
                return move
            }
            spatial = project.timeline.screenMotionClips.map { clip in
                let pose = clip.target
                var move = ScreenMotionClip(id: clip.id, timing: clip.timing,
                    target: .init(scale: pose.scale, rotationX: pose.rotationX, rotationY: pose.rotationY, rotationZ: pose.rotationZ),
                    origin: clip.origin, paceMode: clip.paceMode)
                move.entrance = clip.entrance
                return move
            }
        }
        let mix = project.audio.soundMix
        if !zooms.isEmpty || !spatial.isEmpty { motion = mix.motion }
        if project.audio.clickSounds { clicks = mix.click }
        if project.audio.typingSounds {
            typing = mix.typing
            silentKeys = project.timeline.keyboardEdits?.silentMarkers ?? []
        }
    }

    func cues(for plan: ProjectTimelineMediaPlan) -> [Cue] {
        guard motion != nil || clicks != nil || typing != nil else { return [] }
        let duration = plan.outputDuration
        var cues = movements(duration: duration)
        if let typing {
            // The visual hint bridges pauses. Sound follows only recorded
            // typing strokes, including fast runs compressed by a speed edit.
            for marker in plan.pointer.keyboardMarkers where marker.activity == .typing {
                guard !silentKeys.contains(marker.id) else { continue }
                cues.append(.stroke(typing, at: marker.time))
            }
        }
        if let clicks {
            var lastClick = -Double.infinity
            for segment in plan.pointer.segments {
                for event in segment.track.events where event.time >= segment.outputRange.start && event.time < segment.outputRange.end {
                    if event.kind == .leftClick || event.kind == .rightClick,
                       event.time - lastClick >= 0.115 {
                        cues.append(.click(clicks, at: event.time, repeated: event.time - lastClick < 0.36))
                        lastClick = event.time
                    }
                }
            }
        }
        return cues.sorted { a, b in
            let lhs = a.startFrame, rhs = b.startFrame
            return lhs == rhs ? a.kind.rawValue < b.kind.rawValue : lhs < rhs
        }
    }

    /// Measure actual changes over the camera's resolved windows. A split,
    /// a held shot, or cursor drift has no independent sound of its own.
    private func movements(duration: Double) -> [Cue] {
        guard let motion else { return [] }
        var candidates: [Cue] = []
        func movement(_ start: Double, _ end: Double, change: Double) {
            let length = min(end, duration) - start
            guard start >= 0, length >= 0.10, abs(change) >= 0.11, abs(change) / length >= 0.085 else { return }
            let level = min(1, 0.38 + abs(change)) * min(1, 1.25 / length)
            candidates.append(Cue(time: start + length * 0.5, voice: change > 0 ? .push(motion) : .release(motion), level: level))
        }
        let zoom = ZoomAnimationTrack(zooms, outputDuration: duration)
        func zoomMove(_ start: Double, _ end: Double) {
            guard end > start else { return }
            let a = zoom.sample(at: start).scale
            let b = zoom.sample(at: min(end, duration) - 0.000_01).scale
            movement(start, end, change: log(max(b, 0.01) / max(a, 0.01)))
        }
        for piece in zoom.animations {
            guard let clip = zoom.activeClip(at: piece.startTime), clip.id == piece.id else { continue }
            if clip.paceMode == .pullBack {
                let peak = clip.startTime + clip.pullBackLead
                zoomMove(clip.startTime, peak)
                zoomMove(peak, clip.endTime)
            } else {
                let lead = clip.paceMode == .slowPush ? clip.duration : min(clip.duration, clip.enterDuration)
                zoomMove(clip.startTime, clip.startTime + lead)
                zoomMove(clip.endTime, clip.effectEndTime)
            }
        }
        let track = ScreenMotionTrack(spatial)
        func spatialMove(_ start: Double, _ end: Double, returning: Bool) {
            guard end > start else { return }
            let a = track.sample(at: start, base: ScreenMotionState())
            let b = track.sample(at: min(end, duration) - 0.000_01, base: ScreenMotionState())
            let tilt = hypot(a.rotationX - b.rotationX, a.rotationY - b.rotationY)
            let spin = abs(a.rotationZ - b.rotationZ)
            let change = max(abs(log(max(a.scale, 0.01) / max(b.scale, 0.01))), max(tilt, spin) / 42)
            movement(start, end, change: returning ? -change : change)
        }
        for clip in track.clips {
            let t = clip.timing
            spatialMove(t.startTime, clip.paceMode == .slowPush ? t.endTime : t.leadInEndTime, returning: false)
            spatialMove(t.endTime, t.effectEndTime, returning: true)
        }
        var result: [Cue] = []
        for cue in candidates.sorted(by: { $0.time < $1.time }) {
            if let last = result.last, cue.time - last.time < 0.48 {
                if cue.level > last.level { result[result.count - 1] = cue }
            } else {
                result.append(cue)
            }
        }
        return result
    }
}

/// Keep peak protection independent of the order of edits. Only effects
/// in the same 20 ms window can add to one another. Summing three unrelated
/// track maxima would turn down speech and defeat programme normalisation.
private struct InteractionPeaks: Sendable {
    static let windowsPerSecond = 50
    static let frames = MotionSoundScore.rate / windowsPerSecond
    struct Window: Sendable {
        var motion: Float = 0
        var click: Float = 0
        var typing: Float = 0
    }
    private let windows: [Int: Window]

    init(_ layers: [InteractionSoundLayer]) {
        var bins: [Int: Window] = [:]
        for layer in layers {
            for (index, level) in layer.peaks {
                switch layer.channel {
                case .motion: bins[index, default: Window()].motion = level
                case .click: bins[index, default: Window()].click = level
                case .typing: bins[index, default: Window()].typing = level
                }
            }
        }
        windows = bins
    }

    func peak(for mix: InteractionSoundMix, in range: MediaTimeRange?) -> Float {
        let motion = Float(mix.motionVolume), click = Float(mix.clickVolume), typing = Float(mix.typingVolume)
        let frequency = Double(Self.windowsPerSecond)
        let bins = range.map { Int(floor($0.start * frequency))..<Int(ceil($0.end * frequency)) }
        var maximum: Float = 0
        for (index, window) in windows {
            if let bins, !bins.contains(index) { continue }
            maximum = max(maximum, window.motion * motion + window.click * click + window.typing * typing)
        }
        return maximum
    }
}

/// At most one sparse track per audible family. A timbre change replaces
/// only its own source. Gain changes stay entirely in AVAudioMix.
final class InteractionSoundTrack: Sendable {
    struct Input {
        let channel: InteractionSoundChannel
        let track: AVMutableCompositionTrack
    }
    let cues: [InteractionSoundPlan.Cue]
    private let duration: Double
    private let layers: [InteractionSoundLayer]
    private let peaks: InteractionPeaks

    private init(cues: [InteractionSoundPlan.Cue], duration: Double, layers: [InteractionSoundLayer]) {
        self.cues = cues
        self.duration = duration
        self.layers = layers
        self.peaks = InteractionPeaks(layers)
    }

    static func prepare(_ input: InteractionSoundPlan, plan: ProjectTimelineMediaPlan,
                        reusing previous: InteractionSoundTrack? = nil) async throws -> InteractionSoundTrack? {
        try Task.checkCancellation()
        let cues = input.cues(for: plan)
        guard !cues.isEmpty else { return nil }
        let duration = plan.outputDuration
        let reusable = previous?.duration == duration ? previous : nil
        if let reusable, reusable.cues == cues { return reusable }
        let groups = Dictionary(grouping: cues) { $0.voice.channel }
        var layers: [InteractionSoundLayer] = []
        for channel in InteractionSoundChannel.allCases {
            guard let group = groups[channel] else { continue }
            if let layer = reusable?.layers.first(where: { $0.channel == channel && $0.cues == group }) {
                layers.append(layer)
            } else if let layer = try await InteractionSoundLayer.prepare(group, duration: duration, channel: channel) {
                layers.append(layer)
            }
        }
        guard !layers.isEmpty else { return nil }
        return InteractionSoundTrack(cues: cues, duration: duration, layers: layers)
    }

    func insert(into composition: AVMutableComposition) throws -> [Input] {
        try layers.map { Input(channel: $0.channel, track: try $0.insert(into: composition)) }
    }

    func peak(for mix: InteractionSoundMix, in range: MediaTimeRange? = nil) -> Float {
        peaks.peak(for: mix, in: range)
    }
}

private final class InteractionSoundLayer: @unchecked Sendable {
    let channel: InteractionSoundChannel
    private static let rate = MotionSoundScore.rate
    private let url: URL
    private let loaded: LoadedTimelineTrack
    private let regions: [Region]
    let cues: [InteractionSoundPlan.Cue]
    let peaks: [Int: Float]

    private struct Region {
        let source: Int
        let start: Int
        var end: Int
    }

    private init(channel: InteractionSoundChannel, url: URL, loaded: LoadedTimelineTrack,
                 regions: [Region], cues: [InteractionSoundPlan.Cue], peaks: [Int: Float]) {
        self.channel = channel
        self.url = url
        self.loaded = loaded
        self.regions = regions
        self.cues = cues
        self.peaks = peaks
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static func prepare(_ cues: [InteractionSoundPlan.Cue], duration: Double,
                        channel: InteractionSoundChannel) async throws -> InteractionSoundLayer? {
        try Task.checkCancellation()
        let url = AudioWorkspace.root.appendingPathComponent(UUID().uuidString + ".caf")
        do {
            try FileManager.default.createDirectory(at: AudioWorkspace.root, withIntermediateDirectories: true)
            let (regions, peaks) = try write(cues, duration: duration, to: url)
            guard !regions.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            let loaded = try await TimelinePreviewCompositionLoader.loadTrack(at: url, mediaType: .audio, role: "操作音效")
            try Task.checkCancellation()
            return InteractionSoundLayer(channel: channel, url: url, loaded: loaded, regions: regions, cues: cues, peaks: peaks)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func insert(into composition: AVMutableComposition) throws -> AVMutableCompositionTrack {
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoExporterError.exportFailed("无法准备声音合成轨") }
        func time(_ sample: Int) -> CMTime { CMTime(value: Int64(sample), timescale: CMTimeScale(Self.rate)) }
        for region in regions {
            try track.insertTimeRange(CMTimeRange(start: loaded.timeRange.start + time(region.source),
                duration: time(region.end - region.start)), of: loaded.track, at: time(region.start))
        }
        return track
    }

    private static func write(_ cues: [InteractionSoundPlan.Cue], duration: Double, to url: URL) throws -> ([Region], [Int: Float]) {
        let rate = Double(Self.rate)
        var renderer = try InteractionSoundRenderer(cues: cues, duration: duration)
        var regions: [Region] = []
        for event in renderer.events {
            let start = max(0, event.start), end = event.end
            if let last = regions.last, start - last.end < Int(rate * 0.35) {
                regions[regions.count - 1].end = max(last.end, end)
            } else {
                let source = regions.last.map { $0.source + $0.end - $0.start } ?? 0
                regions.append(Region(source: source, start: start, end: end))
            }
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 2, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(InteractionPeaks.frames)),
              let samples = buffer.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let step = InteractionPeaks.frames
        var peaks: [Int: Float] = [:]
        for region in regions {
            var start = region.start
            while start < region.end {
                try Task.checkCancellation()
                let index = start / step
                let end = min(region.end, (index + 1) * step)
                let peak = renderer.render(start: start, end: end, into: samples)
                if peak > 0 { peaks[index] = peak }
                buffer.frameLength = AVAudioFrameCount(end - start)
                try file.write(from: buffer)
                start = end
            }
        }
        return (regions, peaks)
    }
}

/// Shared by the inline audition and the sparse timeline sources. Accumulate
/// in float before quantising so overlapping fast strokes do not clip in order.
struct InteractionSoundRenderer {
    struct Event {
        let start: Int
        let end: Int
        let pcm: [Int16]
        let gain: Float
    }
    let events: [Event]
    private var first = 0
    private var mix: [Float] = []

    init(cues: [InteractionSoundPlan.Cue], duration: Double) throws {
        let endFrame = Int((duration * Double(MotionSoundScore.rate)).rounded(.down))
        events = try cues.compactMap { cue -> Event? in
            try Task.checkCancellation()
            guard let samples = cue.samples else { throw CocoaError(.fileReadCorruptFile) }
            let start = cue.startFrame
            let end = min(endFrame, start + samples.count / 2)
            guard max(0, start) < end else { return nil }
            return Event(start: start, end: end, pcm: samples, gain: Float(cue.level))
        }
    }

    mutating func render(start: Int, end: Int, into samples: UnsafeMutablePointer<Int16>) -> Float {
        let count = 2 * (end - start)
        if mix.count < count { mix = .init(repeating: 0, count: count) }
        else { mix.withUnsafeMutableBufferPointer { $0.baseAddress?.update(repeating: 0, count: count) } }
        while first < events.count, events[first].end <= start { first += 1 }
        for event in events[first...] {
            if event.start >= end { break }
            if event.end <= start { continue }
            let low = (max(start, event.start) - start) * 2
            let high = (min(end, event.end) - start) * 2
            let offset = (start - event.start) * 2
            for i in low..<high {
                mix[i] += Float(event.pcm[i + offset]) * event.gain
            }
        }
        var peak: Float = 0
        for i in 0..<count {
            var sample = mix[i] / 32768
            if abs(sample) > 0.8 {
                let excess = abs(sample) - 0.8
                sample = copysignf(0.8 + excess / (1 + 5 * excess), sample)
            }
            peak = max(peak, abs(sample))
            samples[i] = Int16(clamping: Int((sample * 32768).rounded()))
        }
        return peak
    }
}
