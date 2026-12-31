import AppKit
import AVFoundation

extension EditorPlaybackController {
    func cropStill(for segmentID: UUID?) -> NSImage? {
        guard !isPlaying, hoverPreviewTime == nil, let segmentID, pausedScreenSegmentID == segmentID,
              pausedScreenTime == latestOutputTime else { return nil }
        return pausedScreenImage
    }

    func refreshPausedFrames(at time: TimeInterval, seekToken: UInt64? = nil) {
        guard isPreviewActive, let preparedMedia, !isPlaying else { return }
        let requestedGeneration = preparedMedia.generation
        let requestedCameraOutput = endpoints?.cameraOutput
        let requestedSeek = seekToken ?? self.seekToken
        let pausedFrameRate = max(frameRate(atOutputTime: time), 1)
        let target = EditorPlaybackClockPolicy.frameLookupTime(time, duration: duration)
        let gridTime = floor(target * Double(pausedFrameRate)) / Double(pausedFrameRate)
        let targetFrame = preparedMedia.composition.frameMetadata(at: target)
        let gridFrame = preparedMedia.composition.frameMetadata(at: gridTime)
        let sameSlices = targetFrame.screenSlice?.id == gridFrame.screenSlice?.id
            && targetFrame.cameraSlice?.id == gridFrame.cameraSlice?.id
        let requestedTime = sameSlices ? gridTime : target
        guard let primaryInput = preparedMedia.screenFrameInput(at: requestedTime) else { return }
        let cameraInput = preparedMedia.cameraFrameInput(at: requestedTime)
        let shouldLoadCamera = cameraInput != nil
        cancelPausedFrameDecode()
        frameClock.isDecodingCamera = shouldLoadCamera
        let screenRequest = PausedPreviewFrameRequest(primaryInput.asset.asset)
        let cameraRequest = cameraInput.map { PausedPreviewFrameRequest($0.asset.asset) }
        let screenTime = CMTime(seconds: primaryInput.assetTime, preferredTimescale: 60_000)
        let cameraTime = CMTime(seconds: cameraInput?.assetTime ?? 0, preferredTimescale: 60_000)
        pausedFrameRequests = [screenRequest] + (cameraRequest.map { [$0] } ?? [])
        let requestedDecode = pausedFrameDecodeToken
        let imageInput = targetFrame.screenSlice.flatMap { slice in
            slice.media?.imagePath.map { path in
                (ProjectFiles.url(path), slice.sourceStart + max(requestedTime - slice.outputStart, 0) * slice.sourceTimeScale)
            }
        }
        pausedFrameTask = Task { [weak self] in
            async let screenImageTask: CGImage? = {
                if let (url, localTime) = imageInput {
                    return ImageMediaFrameCache.shared.cgImage(at: url, time: localTime)
                }
                return try? await screenRequest.image(at: screenTime)
            }()
            async let cameraImageTask: CGImage? = {
                guard let cameraRequest else { return nil }
                return try? await cameraRequest.image(at: cameraTime)
            }()
            let (screenImage, cameraImage) = await (
                screenImageTask,
                cameraImageTask
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.preparedMedia?.generation == requestedGeneration,
                      self.seekToken == requestedSeek,
                      self.pausedFrameDecodeToken == requestedDecode,
                      !self.isPlaying else { return }
                if let screenImage {
                    self.pausedScreenTime = time
                    self.pausedScreenSegmentID = targetFrame.screenSlice?.segmentID
                    self.pausedScreenImage = NSImage(cgImage: screenImage,
                        size: NSSize(width: screenImage.width, height: screenImage.height))
                }
                if self.endpoints?.cameraOutput === requestedCameraOutput {
                    if let cameraImage {
                        self.pausedCameraSourceID = targetFrame.cameraSlice?.sourceID
                        self.pausedCameraImage = NSImage(cgImage: cameraImage,
                            size: NSSize(width: cameraImage.width, height: cameraImage.height))
                    } else if !shouldLoadCamera {
                        self.pausedCameraSourceID = nil
                        self.pausedCameraImage = nil
                    }
                }
                self.frameClock.isDecodingCamera = false
                self.pausedFrameTask = nil
                self.pausedFrameRequests.removeAll(keepingCapacity: true)
            }
        }
    }

    func cancelPausedFrameDecode() {
        pausedFrameDecodeToken &+= 1
        frameClock.isDecodingCamera = false
        pausedFrameTask?.cancel()
        pausedFrameTask = nil
        pausedFrameRequests.forEach { $0.cancel() }
        pausedFrameRequests.removeAll(keepingCapacity: true)
    }
}
