import AVFoundation

extension EditorPlaybackController {
    func beginScrubbing() {
        guard !scrubIsActive else { return }
        cancelQueuedPlayback()
        guard let primaryPlayer else { return }
        if MediaAudition.shared.effect.belongs(to: self) { MediaAudition.shared.effect.stop() }
        endHoverPreview(restoreTransport: false)
        playbackStartToken &+= 1
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cameraPlayer?.cancelPendingSeeks()
        cancelScrubScheduling()
        scrubIsActive = true
        scrubPreviewTime = outputTime
        primaryPlayer.pauseTransport()
        cameraPlayer?.pauseTransport()
        primaryPlayer.cancelPendingSeeks()
        isPlaying = false
        cancelPausedFrameDecode()
        pausedScreenImage = nil
        pausedCameraImage = nil
    }

    func updateScrubbing(to requestedTime: TimeInterval) {
        guard primaryPlayer != nil else {
            seek(to: requestedTime)
            return
        }
        if !scrubIsActive { beginScrubbing() }
        let target = EditorPlaybackClockPolicy.clampedTime(
            requestedTime,
            duration: duration
        )
        latestOutputTime = target
        scrubSeekCoalescer.update(target)
        scheduleScrubSeekIfNeeded()
    }

    func endScrubbing() {
        guard scrubIsActive else { return }
        let finalTime = scrubSeekCoalescer.pendingTarget ?? outputTime
        scrubIsActive = false
        restingClock.publish(finalTime)
        cancelScrubScheduling()
        seek(to: finalTime, pausing: true, loadsPausedFrame: true)
    }

    private func scheduleScrubSeekIfNeeded() {
        guard scrubIsActive, scrubSeekTask == nil, let primaryPlayer,
              let target = scrubSeekCoalescer.takePending() else { return }
        let session = scrubSeekGeneration
        let generation = endpoints?.generation
        seekToken &+= 1
        let token = seekToken
        primarySeekIsPending = true
        scrubSeekTask = Task { @MainActor [weak self] in
            let scrubTolerance = CMTime(seconds: 0.12, preferredTimescale: 60_000)
            let finished = await primaryPlayer.seekTransport(
                to: CMTime(seconds: target, preferredTimescale: 60_000),
                toleranceBefore: scrubTolerance, toleranceAfter: scrubTolerance)
            guard let self, self.scrubSeekGeneration == session else { return }
            self.scrubSeekTask = nil
            guard self.scrubIsActive, self.endpoints?.generation == generation,
                  self.seekToken == token, !Task.isCancelled else { return }
            self.primarySeekIsPending = false
            if finished {
                self.scrubPreviewTime = target
                self.synchronizeCamera(to: target, force: true, exact: false)
                self.advanceDiscontinuity()
            }
            self.scheduleScrubSeekIfNeeded()
        }
    }

    func cancelScrubScheduling() {
        scrubSeekGeneration &+= 1
        scrubPreviewTime = nil
        scrubSeekTask?.cancel()
        scrubSeekTask = nil
        scrubSeekCoalescer.cancel()
    }
}
