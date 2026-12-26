import AVFoundation
import Foundation
import Observation
import RecorderCore

enum VoiceoverError: LocalizedError {
    case short, unavailable, changed, outOfSync, silent, unreadable

    var errorDescription: String? {
        switch self {
        case .silent: appLocalized("麦克风没有收到声音，未添加旁白。请检查麦克风是否静音，或换一个输入设备。")
        case .unreadable: appLocalized("录音文件中没有可播放的声音，未添加旁白。请重新录制。")
        case .short: appLocalized("录音太短，请至少录制 0.25 秒。")
        case .unavailable: appLocalized("请把播放头移到片尾之前，再开始录音。")
        case .changed: appLocalized("录音时项目或主轨发生了变化，未插入旁白。")
        case .outOfSync: appLocalized("画面播放中断，旁白已在中断处停止。")
        }
    }
}

extension EditorStore {
    /// Plan against the entire available suffix while recording. Never lay
    /// the live take over another clip, a locked track or background music.
    func voiceoverLane(for timing: OverlayTiming, preferred: Int? = nil) -> Int {
        let locks = trackLocks.tracks
        let rows = Dictionary(grouping: project.timeline.audioClips, by: \.lane)
        func available(_ lane: Int) -> Bool {
            !locks.contains(.audio(lane)) && (rows[lane] ?? []).allSatisfy {
                $0.kind == .voiceover && ($0.timing.endTime <= timing.startTime || $0.timing.startTime >= timing.endTime)
            }
        }
        if let preferred, available(preferred) { return preferred }
        return rows.keys.sorted().first(where: available)
            ?? AudioDropPlacement.newLane(after: Array(rows.keys), locks: locks)
    }

    /// Keep the original take in the package. Only trim the timeline
    /// occurrence, so the user can still adjust the in/out points later.
    @discardableResult
    func addVoiceover(from file: URL, at start: TimeInterval, sourceStart: TimeInterval = 0,
                      duration: TimeInterval, package: URL, preferredLane: Int? = nil) throws -> AudioClip {
        guard start.isFinite, start >= 0, duration.isFinite, duration > start,
              sourceStart.isFinite, sourceStart >= 0 else { throw VoiceoverError.unavailable }
        let take = try AVAudioFile(forReading: file)
        let seconds = Double(take.length) / take.fileFormat.sampleRate
        guard seconds.isFinite, seconds - sourceStart >= 0.25, duration - start >= 0.25 else {
            throw VoiceoverError.short
        }
        var timeline = project.timeline
        let path = "assets/voiceover-\(UUID()).m4a"
        let used = Set(timeline.mediaAssets.map(\.displayName))
        var n = 1
        while used.contains("\(appLocalized("旁白")) \(n)") { n += 1 }
        let name = "\(appLocalized("旁白")) \(n)"
        let timing = OverlayTiming(startTime: start, duration: min(seconds - sourceStart, duration - start))
        let defaults = EditorAudioClipDefaults(kind: .voiceover)
        var clip = AudioClip(timing: timing, sourcePath: path, sourceStart: sourceStart, volume: defaults.volume,
                             fadeIn: defaults.fadeIn, fadeOut: defaults.fadeOut, kind: .voiceover)
        clip.lane = voiceoverLane(for: timing, preferred: preferredLane)
        timeline.mediaAssets.append(.init(path: path, kind: .audio, name: name))
        timeline.audioClips.append(clip)
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try apply(command, actionName: appLocalized("录制旁白"), registersUndo: true) {
            let url = try ProjectStore.destinationForArtwork(path, in: package)
            try FileManager.default.copyItem(at: file, to: url)
        }
        selection = .audioClip(clip.id)
        return clip
    }
}

/// Lives with one editor's transport. The capture session starts only on
/// explicit confirmation. Neither playback gain nor speed enters the project.
@MainActor @Observable
final class EditorVoiceover: EditorPlaybackTimelineObserver {
    enum Phase { case idle, preparing, recording, finishing }
    private(set) var phase: Phase = .idle
    private(set) var isSaving = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var recordingLane: Int?
    private(set) var missingSignal = false
    var microphone: VoiceoverMicrophone = .recorder
    var recordingStart: TimeInterval { take?.start ?? 0 }

    func peaks(from start: TimeInterval, to end: TimeInterval) -> [Float] {
        guard let take, let trim = take.sourceStart else { return [] }
        return take.waveform.peaks(from: trim + start, to: trim + end)
    }
    var isActive: Bool { phase != .idle }

    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var take: Take?

    @MainActor private final class Take {
        let waveform: VoiceoverWaveform
        let input: MicrophoneRecorder
        let file = AudioWorkspace.root.appendingPathComponent("voiceover-\(UUID()).m4a")
        let package: URL
        let sequence: SourceSequence
        let start: TimeInterval
        let duration: TimeInterval
        let level: Float
        let speed: EditorPlaybackController.ReviewSpeed
        let repeats: Bool
        weak var player: EditorPlaybackController?
        weak var store: EditorStore?
        var sourceStart: TimeInterval?
        let onError: (String) -> Void
        let onInserted: () -> Void

        init(package: URL, player: EditorPlaybackController, store: EditorStore,
             onError: @escaping (String) -> Void, onInserted: @escaping () -> Void) {
            waveform = VoiceoverWaveform(maximumDuration: player.duration - player.outputTime + 5)
            input = MicrophoneRecorder { [waveform] sample in waveform.append(sample) }
            self.package = package
            self.store = store
            self.player = player
            sequence = store.project.timeline.sourceSequence
            start = player.outputTime
            duration = player.duration
            level = player.monitorLevel
            speed = player.reviewSpeed
            repeats = player.repeatsPreview
            self.onError = onError
            self.onInserted = onInserted
        }

        func prepare(deviceID: String?, startInput: @MainActor (MicrophoneRecorder, URL, String?) async throws -> Void) async throws {
            try await startInput(input, file, deviceID)
            // Normal input proceeds on the first packet, including very
            // quiet microphones. Retry a completely silent stream once,
            // before starting the picture. Never restart during speech.
            guard waveform.lastSignal == nil else { return }
            for _ in 0..<15 {
                if waveform.lastSignal != nil { return }
                if waveform.hasSilentPreroll { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard waveform.hasSilentPreroll else { return }
            try await input.stop()
            let originalDevice = await input.releaseInputForRetry()
            try Task.checkCancellation()
            waveform.reset()
            try await startInput(input, file, originalDevice ?? deviceID)
        }

        var stillCurrent: Bool {
            package == ProjectFiles.package && store?.project.timeline.sourceSequence.matchesStructure(of: sequence) == true
        }

        func restore() {
            guard let player else { return }
            player.pause()
            player.setMonitorLevel(level)
            player.setReviewSpeed(speed)
            player.repeatsPreview = repeats
        }
    }

    func begin(player: EditorPlaybackController, store: EditorStore, deviceID: String?,
               onError: @escaping (String) -> Void, onInserted: @escaping () -> Void,
               startInput: @escaping @MainActor (MicrophoneRecorder, URL, String?) async throws -> Void = {
                   try await $0.start(to: $1, deviceUniqueID: $2)
               }) {
        guard !isActive else { return }
        guard player.canPlay, player.isPreviewActive, player.duration - player.outputTime >= 0.25,
              let package = ProjectFiles.package else { onError(VoiceoverError.unavailable.localizedDescription); return }
        EditorAssetMonitor.shared.returnToProgramme()
        MediaAudition.shared.stop()
        player.endHoverPreview()
        player.pause()
        let run = Take(package: package, player: player, store: store,
                       onError: onError, onInserted: onInserted)
        take = run
        elapsed = 0
        missingSignal = false
        phase = .preparing
        run.input.onUnexpectedStop = { [weak self, weak run] error in
            guard let self, self.take === run else { return }
            self.finish(keep: false, error: error)
        }
        startup = Task { [weak self, weak player] in
            do {
                try FileManager.default.createDirectory(at: AudioWorkspace.root, withIntermediateDirectories: true)
                try await run.prepare(deviceID: deviceID, startInput: startInput)
                try Task.checkCancellation()
                guard let self, let player, self.take === run, self.phase == .preparing,
                      run.stillCurrent, player.canPlay, player.isPreviewActive,
                      abs(player.outputTime - run.start) < 0.05 else { throw VoiceoverError.changed }
                self.startup = nil
                player.setMonitorLevel(0)
                player.setReviewSpeed(.normal)
                player.repeatsPreview = false
                self.recordingLane = run.store?.voiceoverLane(
                    for: .init(startTime: run.start, duration: run.duration - run.start)
                )
                player.play()
                self.phase = .recording
                player.addNativeTimelineObserver(self)
                self.ticker = Task { [weak self] in
                    while !Task.isCancelled {
                        self?.update(run)
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
            } catch {
                guard let self, self.take === run, self.phase != .finishing else { return }
                self.startup = nil
                self.finish(keep: false, error: error)
            }
        }
    }

    // Follow the same display ticks as the playhead. Leave discontinuities
    // and end-of-playback to the capture watchdog, never to a drawn frame.
    func editorPlaybackTimelineDidUpdate(_ snapshot: EditorPlaybackTimelineSnapshot) {
        guard phase == .recording, snapshot.isPlaying, !snapshot.isSeeking, let take else { return }
        let offset = snapshot.outputTime - take.start
        if offset > elapsed, offset <= elapsed + 0.15 {
            elapsed = min(offset, take.duration - take.start)
        }
    }

    private func update(_ run: Take) {
        guard take === run, phase == .recording else { return }
        guard let player = run.player, run.stillCurrent else {
            finish(keep: false, error: VoiceoverError.changed)
            return
        }
        // Read the transport clock directly. Display ticks may be throttled
        // when the preview is occluded or a frame is expensive to render.
        let transportTime = player.primaryPlayer?.currentTimeSeconds ?? player.outputTime
        let offset = max(0, (transportTime.isFinite ? transportTime : player.outputTime) - run.start)
        let recorded = run.input.recordedSourceTime(atHostTime: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
        // The first microphone packet precedes the first moving picture by
        // the AVPlayer preroll. Trim that latency, not the user's speech.
        if run.sourceStart == nil, offset > 0.01, let recorded {
            run.sourceStart = max(0, recorded - offset)
        }
        // Keep silence on the timeline. A speaker may simply have paused.
        let lastSignal = max(0, (run.waveform.lastSignal ?? 0) - (run.sourceStart ?? 0))
        let silent = offset - lastSignal > 1.5
        if missingSignal != silent { missingSignal = silent }
        if let recorded, (run.sourceStart == nil && recorded > 3
            || abs(recorded - (run.sourceStart ?? recorded) - offset) > 0.45) {
            finish(keep: elapsed >= 0.25, error: VoiceoverError.outOfSync)
            return
        }
        if offset > elapsed + 0.05 { elapsed = offset }
        if offset + run.start >= run.duration - 0.01 {
            reachedEnd()
        } else if !player.isPlaying {
            finish(keep: true)
        }
    }

    /// AVPlayer can post the end notification between two level-meter ticks.
    /// Seal the take on the programme clock before normal preview rewind.
    func reachedEnd() {
        guard phase == .recording, let run = take else { return }
        elapsed = run.duration - run.start
        finish(keep: true)
    }

    func finish(keep: Bool, error: Error? = nil) {
        guard let run = take, phase != .finishing else { return }
        let wasRecording = phase == .recording
        isSaving = keep && wasRecording
        phase = .finishing
        ticker?.cancel()
        ticker = nil
        let pending = startup
        pending?.cancel()
        startup = nil
        run.input.onUnexpectedStop = nil
        if wasRecording {
            run.player?.removeNativeTimelineObserver(self)
            run.restore()
            if error == nil, let player = run.player {
                let last = player.outputTime - run.start
                if last <= elapsed + 0.25 { elapsed = max(elapsed, last) }
            }
        }
        let end = min(run.start + elapsed, run.duration)
        Task { [self] in
            // Cancellation can race a pending permission sheet or first
            // packet. Do not publish or unlink until the writer is closed.
            await pending?.value
            defer {
                try? FileManager.default.removeItem(at: run.file)
                take = nil
                isSaving = false
                recordingLane = nil
                missingSignal = false
                elapsed = 0
                phase = .idle
            }
            do {
                if wasRecording || run.input.recordingStartedAt != nil { try await run.input.stop() }
                if keep, wasRecording {
                    let trim = run.sourceStart ?? 0
                    try await VoiceoverWaveform.verify(file: run.file, sourceStart: trim, duration: end - run.start,
                                                       hadSignal: (run.waveform.lastSignal ?? 0) > trim)
                    guard run.stillCurrent, let store = run.store else { throw VoiceoverError.changed }
                    try store.addVoiceover(from: run.file, at: run.start, sourceStart: trim,
                                           duration: end, package: run.package, preferredLane: recordingLane)
                    run.onInserted()
                }
                if let error { run.onError(error.localizedDescription) }
            } catch let writerError {
                if keep || error != nil { run.onError((error ?? writerError).localizedDescription) }
            }
            if wasRecording, run.stillCurrent, run.player?.canPlay == true {
                run.player?.seek(to: run.start)
            }
        }
    }
}
