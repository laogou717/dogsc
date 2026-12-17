import AVFoundation

/// Only a running, looping preview prepares the next pair. The current
/// composition owns playback until the scheduled boundary. A cancelled
/// read, late decoder or short loop can always use the ordinary seek path.
@MainActor
final class PreviewRepeatHead {
    @MainActor
    struct Lane {
        let player: AVPlayer
        let item: AVPlayerItem
        let output: AVPlayerItemVideoOutput

        init(copying source: AVPlayerItem, muted: Bool) {
            item = AVPlayerItem(asset: source.asset)
            item.videoComposition = source.videoComposition
            item.audioMix = source.audioMix
            item.audioTimePitchAlgorithm = source.audioTimePitchAlgorithm
            output = AVPlayerItemVideoOutput(pixelBufferAttributes: EditorPlaybackMediaEndpoints.pixelBufferAttributes)
            item.add(output)
            player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .pause
            player.automaticallyWaitsToMinimizeStalling = false
            player.isMuted = muted
        }
    }

    let main: Lane
    let camera: Lane?
    private let speed: Float
    private var priming: Task<Void, Never>?
    private var primed = false
    private var deadline: CMTime?
    var scheduled: Bool { deadline != nil }
    private let clock = CMClockGetHostTimeClock()

    init(screen: AVPlayerItem, camera: AVPlayerItem?, volume: Float, speed: Float) {
        self.speed = speed
        main = Lane(copying: screen, muted: false)
        main.player.volume = volume
        self.camera = camera.map { Lane(copying: $0, muted: true) }
        main.player.defaultRate = speed
    }

    func prepare(remaining: Double) {
        guard deadline == nil, main.player.readyForHostClock,
              camera?.player.readyForHostClock != false else { return }
        if !primed {
            if priming == nil {
                let speed = self.speed
                priming = Task { @MainActor [weak self, main, camera] in
                    guard !Task.isCancelled, await main.player.prerollTransport(atRate: speed),
                          !Task.isCancelled else { return }
                    if let camera, !(await camera.player.prerollTransport(atRate: speed)) { return }
                    if !Task.isCancelled { self?.primed = true }
                }
            }
            return
        }
        // A scheduled rate change on the audio timebase can take effect
        // before the video clock if it is committed too far in advance.
        let lead = speed == 1 ? 0.30 : 0.17
        guard (0.12...lead).contains(remaining) else { return }
        let host = CMClockGetTime(clock) + CMTime(seconds: remaining, preferredTimescale: 60_000)
        guard main.player.playAligned(speed, time: .zero, host: host),
              camera?.player.playAligned(speed, time: .zero, host: host) != false else {
            cancel()
            return
        }
        deadline = host
    }

    func stillAligned(with remaining: Double) -> Bool {
        guard let deadline else { return true }
        return abs((deadline - CMClockGetTime(clock)).seconds - remaining) < 0.045
    }

    func readyTime() -> Double? {
        guard let deadline, main.player.readyForHostClock, main.player.rate > 0,
              camera?.player.readyForHostClock != false else { return nil }
        let drift = (CMClockGetTime(clock) - deadline).seconds
        guard drift >= -0.08, drift <= 0.15 else { return nil }
        let time = main.player.currentTime().seconds
        guard time.isFinite else { return nil }
        return max(0, time)
    }

    func cancel() {
        priming?.cancel()
        main.player.pauseTransport()
        camera?.player.pauseTransport()
    }
}
