import AVFoundation

extension EditorPlaybackController {
    var hoverRenderTick: EditorPlaybackRenderTick? {
        guard let endpoints, let hoverPreviewTime else { return nil }
        let time = EditorPlaybackClockPolicy.clampedTime(
            hoverPreviewTime,
            duration: duration
        )
        let frame = preparedMedia?.composition.frameMetadata(at: time)
        return EditorPlaybackRenderTick(
            mediaGeneration: endpoints.generation,
            discontinuityID: discontinuityID,
            outputTime: time,
            itemTime: CMTime(seconds: time, preferredTimescale: 60_000),
            cameraIsAvailable: frame?.usesPrimaryFrameForCamera == true || cameraIsAvailable(at: time),
            isPlaying: false,
            sourceFrame: frame
        )
    }

    func updateHoverPreview(to requestedTime: TimeInterval) {
        guard !isPlaying, !scrubIsActive, !primarySeekIsPending, primaryPlayer != nil else { return }
        let target = EditorPlaybackClockPolicy.clampedTime(
            requestedTime,
            duration: duration
        )
        hoverSeekCoalescer.update(target)
        scheduleHoverSeekIfNeeded()
    }

    func endHoverPreview() {
        endHoverPreview(restoreTransport: true)
    }

    func endHoverPreview(restoreTransport: Bool) {
        let wasPreviewing = hoverPreviewTime != nil
        let needsTransportRestore = wasPreviewing || hoverSeekInFlightCount > 0
        let hasScheduledHover = hoverSeekTask != nil
            || hoverSeekCoalescer.pendingTarget != nil
        guard needsTransportRestore || hasScheduledHover else { return }
        hoverSeekGeneration &+= 1
        hoverSeekTask?.cancel()
        hoverSeekTask = nil
        hoverSeekCoalescer.cancel()
        hoverSeekInFlightCount = 0
        if wasPreviewing {
            hoverPreviewTime = nil
        }
        guard needsTransportRestore, let primaryPlayer else { return }
        primaryPlayer.cancelPendingSeeks()
        guard restoreTransport, !isPlaying else { return }
        let target = EditorPlaybackClockPolicy.clampedTime(
            outputTime,
            duration: duration
        )
        seekToken &+= 1
        let requestedSeek = seekToken
        let requestedGeneration = endpoints?.generation
        primarySeekIsPending = true
        primaryPlayer.cancelPendingSeeks()
        Task { [weak self] in
            let finished = await primaryPlayer.seekTransport(
                to: CMTime(seconds: target, preferredTimescale: 60_000),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard let self,
                  self.seekToken == requestedSeek,
                  self.endpoints?.generation == requestedGeneration else { return }
            self.primarySeekIsPending = false
            guard finished, !self.isPlaying else { return }
            self.synchronizeCamera(to: target, force: true)
        }
    }

    private func scheduleHoverSeekIfNeeded() {
        guard hoverSeekTask == nil, hoverSeekInFlightCount == 0,
              !isPlaying, !scrubIsActive else { return }
        hoverSeekTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.hoverSeekTask = nil
            guard !self.isPlaying, !self.scrubIsActive,
                  let target = self.hoverSeekCoalescer.takePending() else { return }
            self.performHoverSeek(to: target)
        }
    }

    private func performHoverSeek(to target: TimeInterval) {
        guard let primaryPlayer, !isPlaying, !scrubIsActive else { return }
        let requestedHoverGeneration = hoverSeekGeneration
        hoverSeekInFlightCount += 1
        seekToken &+= 1
        let requestedSeek = seekToken
        let requestedGeneration = endpoints?.generation
        cameraSeekToken &+= 1
        cameraSeekIsPending = false
        cameraPlayer?.cancelPendingSeeks()
        primaryPlayer.cancelPendingSeeks()
        Task { [weak self] in
            let hoverTolerance = CMTime(seconds: 0.12, preferredTimescale: 60_000)
            let finished = await primaryPlayer.seekTransport(
                to: CMTime(seconds: target, preferredTimescale: 60_000),
                toleranceBefore: hoverTolerance,
                toleranceAfter: hoverTolerance
            )
            guard let self else { return }
            let belongsToCurrentHoverSession = self.hoverSeekGeneration
                == requestedHoverGeneration
            if belongsToCurrentHoverSession {
                self.hoverSeekInFlightCount = max(self.hoverSeekInFlightCount - 1, 0)
            }
            defer {
                if belongsToCurrentHoverSession { self.scheduleHoverSeekIfNeeded() }
            }
            guard belongsToCurrentHoverSession,
                  self.seekToken == requestedSeek,
                  self.endpoints?.generation == requestedGeneration,
                  finished else { return }
            let alreadySameTime = self.hoverPreviewTime == target
            self.hoverPreviewTime = target
            self.synchronizeCamera(to: target, force: true, exact: false)
            if alreadySameTime {
                self.advanceDiscontinuity()
            }
        }
    }
}
