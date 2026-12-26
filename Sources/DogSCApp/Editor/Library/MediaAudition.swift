import AVFoundation
import Observation
import RecorderCore

/// Per-window, per-file state. Neither listening nor setting in/out points
/// edits the project. Only the range, never the listening position, is placed.
@MainActor @Observable
final class EditorMediaExcerpt {
    let path: String
    private(set) var duration: Double = 0
    private(set) var range: ClosedRange<Double>?
    private var wholeFilePreview = false
    var position: Double = 0
    var isPlaying = false

    init(path: String) {
        self.path = path
    }

    var bounds: ClosedRange<Double> { range ?? 0...duration }
    var playbackRange: ClosedRange<Double>? { wholeFilePreview ? nil : range }
    var listeningBounds: ClosedRange<Double> { playbackRange ?? 0...duration }
    var length: Double { listeningBounds.upperBound - listeningBounds.lowerBound }
    var elapsed: Double { min(length, max(0, position - listeningBounds.lowerBound)) }

    func loadDuration(_ length: Double?) {
        guard let length, length.isFinite, length > 0, length != duration else { return }
        duration = length
        range = Self.clamped(range, duration: duration)
        if position > duration { position = bounds.lowerBound }
    }

    func setRange(_ marks: ClosedRange<Double>?) {
        wholeFilePreview = false
        range = Self.clamped(marks, duration: duration)
    }

    private static func clamped(_ range: ClosedRange<Double>?, duration: Double) -> ClosedRange<Double>? {
        guard let range, duration.isFinite, duration > 0,
              range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
        let start = max(0, range.lowerBound), end = min(duration, range.upperBound)
        guard end - start >= 0.05 - 1e-8, start > 0 || end < duration else { return nil }
        return start...end
    }

    func pause() {
        let monitor = EditorAssetMonitor.shared.playback
        if monitor.mediaSource === self { monitor.pause() }
        if MediaAudition.shared.playingPath == path { MediaAudition.shared.pause() }
    }

    func select(_ marks: ClosedRange<Double>?) {
        pause()
        setRange(marks)
        position = bounds.lowerBound
        let monitor = EditorAssetMonitor.shared.playback
        if monitor.mediaSource === self { monitor.syncMediaRange() }
    }

    func rewind() {
        wholeFilePreview = false
        position = bounds.lowerBound
    }

    /// Listen beyond an edit to check the cut without losing the selected
    /// passage. Play/pause resumes that audition; adding still uses range.
    func start(at point: Double?) -> Double {
        if let point {
            wholeFilePreview = range != nil && (point < bounds.lowerBound || point >= bounds.upperBound)
        }
        let start = listeningBounds.lowerBound
        let time = point ?? position
        guard time.isFinite, time >= start else { return start }
        guard duration > 0 else { return max(0, time) }
        if point != nil { return min(time, max(start, listeningBounds.upperBound - 0.01)) }
        return time >= listeningBounds.upperBound - 0.005 ? start : time
    }
}

/// AVPlayer can still report the previous position while seeking. Arm a
/// selection's end only after arriving at its start. Otherwise jumping back
/// into a selection from a later time can end the new preview immediately.
@MainActor
final class EditorAudioSeek {
    private var generation = 0
    private(set) var pending = false

    func cancel() {
        generation &+= 1
        pending = false
    }

    func start(_ player: AVPlayer, at seconds: Double, until end: Double?, play: Bool,
               failure: @escaping @MainActor () -> Void) {
        generation &+= 1
        let request = generation
        pending = true
        player.pause()
        player.currentItem?.forwardPlaybackEndTime = .invalid
        let target = CMTime(seconds: seconds, preferredTimescale: 48_000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, request == self.generation else { return }
                self.pending = false
                guard finished else { failure(); return }
                if play {
                    if let end, end > seconds {
                        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 48_000)
                    }
                    player.play()
                }
            }
        }
    }
}

/// A single sound channel for imported files and bundled music. Progress
/// changes only the active excerpt, never the whole grid or document.
@MainActor
final class MediaAudition {
    static let shared = MediaAudition()
    let effect = InteractionSoundAudition()
    private var current: EditorMediaExcerpt?
    var loadedPath: String? { current?.path }
    var playingPath: String? { current?.isPlaying == true ? loadedPath : nil }
    private var player: AVPlayer?
    private var periodic: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private let seek = EditorAudioSeek()
    private let makePlayer: (AVPlayerItem) -> AVPlayer

    init(makePlayer: @escaping (AVPlayerItem) -> AVPlayer = { AVPlayer(playerItem: $0) }) {
        self.makePlayer = makePlayer
    }

    func toggle(_ source: EditorMediaExcerpt, from point: Double? = nil,
                failure: (@MainActor (String) -> Void)? = nil) {
        if current === source, source.isPlaying, point == nil {
            pause()
            return
        }
        if current !== source {
            stop()
            install(source, failure: failure)
        }
        guard let player else { return }
        let start = source.start(at: point)
        source.position = start
        source.isPlaying = true
        seek.start(player, at: start, until: source.playbackRange?.upperBound, play: true) { [weak source] in
            source?.isPlaying = false
        }
    }

    private func install(_ source: EditorMediaExcerpt, failure: (@MainActor (String) -> Void)?) {
        let item = AVPlayerItem(url: URL(fileURLWithPath: source.path))
        let player = makePlayer(item)
        self.player = player
        current = source
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self, weak source] _ in
            MainActor.assumeIsolated {
                guard let self, let source, self.current === source, source.isPlaying, !self.seek.pending else { return }
                self.stop()
                source.rewind()
            }
        }
        periodic = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
            [weak self, weak source] _ in
            MainActor.assumeIsolated {
                guard let self, let source, self.current === source, source.isPlaying else { return }
                self.readPosition()
            }
        }
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            guard status != .unknown else { return }
            Task { @MainActor [weak self, weak observed] in
                guard let self, let observed, self.player?.currentItem === observed else { return }
                if status == .failed {
                    stop()
                    failure?(appLocalized("无法试听这段音频，请检查素材文件。"))
                } else {
                    current?.loadDuration(observed.duration.seconds)
                }
            }
        }
    }

    private func readPosition() {
        guard !seek.pending, let current, let seconds = player?.currentTime().seconds, seconds.isFinite else { return }
        current.position = max(0, min(seconds, current.playbackRange?.upperBound ?? seconds))
    }

    func pause() {
        player?.pause()
        if current?.isPlaying == true { readPosition() }
        current?.isPlaying = false
        seek.cancel()
    }

    func stop() {
        effect.stop()
        guard player != nil else { return }
        pause()
        if let periodic { player?.removeTimeObserver(periodic) }
        periodic = nil
        statusObserver?.invalidate()
        statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player = nil
        current = nil
    }
}
