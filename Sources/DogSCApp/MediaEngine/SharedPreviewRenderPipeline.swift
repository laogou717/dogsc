import AVFoundation
import CoreImage
import CoreMedia
import Metal
import QuartzCore
import RecorderCore

extension SharedPreviewEngine {
    enum DrawableSubmission {
        case submitted
        case superseded
        case retry
    }

    func renderDrawable(
        for job: PreviewRenderJob,
        renderCompletion: @escaping @Sendable (Bool) -> Void
    ) -> DrawableSubmission {
        let timing = job.diagnostics
        let load = job.playbackLoad
        let renderStarted = timing == nil && load == nil ? 0 : CACurrentMediaTime()
        var didSubmit = false
        defer {
            if let timing, !didSubmit { timing.owner.failed(timing) }
        }
        if PreviewRenderValidity.shouldDiscardBeforeRendering(
            isPausedFrame: job.isPausedFrame,
            generation: job.generation,
            latestGeneration: renderGeneration
        ) {
            return .superseded
        }
        guard let device = job.metalLayer.device else {
            return .retry
        }
        if self.queueColorContract != job.colorContract {
            self.queueColorContract = job.colorContract
            guard let commandQueue = device.makeCommandQueue() else {
                return .retry
            }
            self.queueContext = job.colorProfile.makeMetalContext(
                commandQueue: commandQueue,
                cacheIntermediates: false
            )
            self.queueCommandQueue = commandQueue
            self.queuePreparedEffectSignatures.removeAll(keepingCapacity: false)
        }
        guard let context = self.queueContext,
              let commandQueue = self.queueCommandQueue else {
            return .retry
        }
        let rendered: CIImage
        let renderSize: CompositionSize
        if let picture = job.preparedPicture {
            let base = CIImage(cvPixelBuffer: picture.buffer)
            rendered = SharedFrameRenderer.applyingSubtitle(job.monitorSubtitle, to: base, canvasRect: base.extent)
            renderSize = CompositionSize(width: rendered.extent.width, height: rendered.extent.height)
        } else if let image = SharedPreviewFramePipeline.render(plan: job.plan, resources: job.resources) {
            rendered = image
            renderSize = job.canvasSize
        } else {
            return .retry
        }
        let expectedTextureWidth = max(
            Int(job.destinationPixelSize.width.rounded()),
            2
        )
        let expectedTextureHeight = max(
            Int(job.destinationPixelSize.height.rounded()),
            2
        )
        let displayBounds = CGRect(
            x: 0,
            y: 0,
            width: max(job.destinationPixelSize.width, 2),
            height: max(job.destinationPixelSize.height, 2)
        )
        let scaled = Self.previewDestinationImage(rendered, canvasSize: renderSize,
                                                  bounds: displayBounds)
        let graphFinished = timing == nil ? 0 : CACurrentMediaTime()
        let drawable = job.drawable
        guard drawable.layer === job.metalLayer,
              drawable.texture.width == expectedTextureWidth,
              drawable.texture.height == expectedTextureHeight else {
            return .retry
        }
        if let load {
            let shared = job.preparedPicture != nil
            drawable.addPresentedHandler { load.presented(at: $0.presentedTime, shared: shared) }
        }
        if let observer = onDrawablePresented {
            let time = job.plan.scene.time
            drawable.addPresentedHandler { if $0.presentedTime > 0 { observer($0.presentedTime, time) } }
        }
        let drawableAcquired = timing == nil ? 0 : CACurrentMediaTime()
        let destination = CIRenderDestination(mtlTexture: drawable.texture, commandBuffer: nil)
        destination.colorSpace = job.colorProfile.outputColorSpace
        destination.isFlipped = true
        guard (!job.isPausedFrame || job.generation == renderGeneration),
              job.presentationEpochID == presentationEpochID else { return .superseded }
        let renderTask: CIRenderTask
        do {
            renderTask = try context.startTask(toRender: scaled, from: displayBounds,
                                               to: destination, at: .zero)
        } catch {
            return .retry
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            return .retry
        }
        guard (!job.isPausedFrame || job.generation == renderGeneration),
              PreviewRenderValidity.shouldPresent(
            jobEpochID: job.presentationEpochID,
            latestEpochID: presentationEpochID
        ) else {
            commandBuffer.commit()
            return .superseded
        }
        if let timing {
            let encodedAt = CACurrentMediaTime()
            timing.owner.encoded(timing,
                queueMS: (renderStarted - timing.queuedAt) * 1_000,
                graphMS: (graphFinished - renderStarted) * 1_000,
                drawableWaitMS: (drawableAcquired - graphFinished) * 1_000,
                encodeMS: (encodedAt - drawableAcquired) * 1_000)
            let clock = playbackSource?.clock
            drawable.addPresentedHandler { drawable in
                let at = drawable.presentedTime
                let mediaTime = clock.map { CMSyncConvertTime(CMTime(seconds: at, preferredTimescale: 1_000_000_000),
                    from: CMClockGetHostTimeClock(), to: $0).seconds }
                timing.owner.presented(timing, at: at, mediaTime: mediaTime)
            }
            timing.owner.collectRenderInfo(renderTask, for: timing, slow: encodedAt - drawableAcquired >= 0.04)
        }
        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { completed in
            if let load {
                let now = CACurrentMediaTime()
                load.rendered(at: now, cost: completed.status == .completed ? now - renderStarted : .infinity)
            }
            if completed.status != .completed, let timing { timing.owner.failed(timing) }
            renderCompletion(completed.status == .completed)
        }
        commandBuffer.commit()
        didSubmit = true

        scheduleEffectPreparation(for: job, context: context, device: device)
        return .submitted
    }
}
