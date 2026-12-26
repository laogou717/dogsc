import CoreImage
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import RecorderCore

/// Branches, output size and resource availability identify the graph. Do not
/// key on every animated coordinate: that would warm every slider tick again.
struct PreviewEffectPrewarmSignature: Hashable {
    let width: Int
    let height: Int
    let texture: LensTexture
    let branches: [Bool]
    let mosaicStyles: [String]
    let stickerBranches: [[Bool]]
    let animationBranches: [[Bool]]

    init(plan: FrameRenderPlan, resources: SharedFrameRenderResources, size: CGSize) {
        let scene = plan.scene
        texture = scene.screen.texture
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())
        let chrome: Bool
        if case .chrome = scene.screen.decoration { chrome = true } else { chrome = false }
        branches = [
            !SharedFrameRenderer.isIdentityProjection(scene.screen), chrome,
            scene.screen.cornerRadius > 0, scene.screen.borderWidth > 0,
            (scene.screen.shadow?.opacity ?? 0) > 0,
            scene.screen.opacity > 0 && scene.screen.opacity < 1,
            scene.cursor != nil && resources.cursor != nil,
            (scene.cursor?.blurRadius ?? 0) > 0.35,
            scene.screen.vignette > 0, scene.screen.exposure != nil,
            scene.screen.fieldBlur > 0.15,
            scene.screen.fieldBlur > 0.15 && scene.screen.focusBandAngle != nil,
            scene.screen.zoomBlur > 0.15,
            hypot(scene.screen.motionBlur.x, scene.screen.motionBlur.y) > 0.35,
            (scene.camera?.opacity ?? 0) > 0 && resources.camera != nil,
            (scene.camera?.borderWidth ?? 0) > 0,
            (scene.camera?.shadow?.opacity ?? 0) > 0,
            (scene.camera?.opacity ?? 1) < 1,
            scene.background.blurRadius > 0,
            scene.stickerBackdrop.screenBlur > 0,
            scene.stickerBackdrop.cameraBlur > 0,
            scene.stickerBackdrop.screenSuppression > 0,
            scene.stickerBackdrop.cameraSuppression > 0,
        ]
        mosaicStyles = scene.screen.mosaics.map { $0.style.rawValue }
        stickerBranches = scene.stickers.map {
            [$0.cornerRadius > 0, $0.borderWidth > 0, $0.shadowOpacity > 0,
             $0.backdropBlur > 0, $0.opacity < 1, abs($0.rotationRadians) > 0.001,
             resources.stickers[$0.relativePath] != nil, $0.opacity > 0 && $0.scale > 0]
        }
        animationBranches = scene.animations.map {
            [$0.opacity < 1, $0.movingMatte != nil, $0.hostsCamera, $0.mainTrackInset != nil]
        }
    }
}

/// The presentation drawable belongs to the GPU until it completes. Idle
/// preparation must never pin a drawable, layer or presentation callbacks.
/// Only the latest scheduled snapshot is retained by the render queue.
final class PreviewEffectPreparation: @unchecked Sendable {
    let generation: UInt64
    let presentationEpochID: UInt64
    let effectPrewarmPlans: [FrameRenderPlan]
    let resources: SharedFrameRenderResources
    let fromMotion: Bool
    let destinationPixelSize: CGSize
    let colorProfile: CoreImageFrameColorProfile
    let colorContract: FrameColorContract?

    init(_ job: PreviewRenderJob) {
        generation = job.generation
        presentationEpochID = job.presentationEpochID
        effectPrewarmPlans = job.effectPrewarmPlans
        // Prewarm plans describe a different instant and may move a sticker.
        fromMotion = job.plan.scene.insertedMotion != nil
        var inputs = job.resources
        inputs.preparedStickers.removeAll()
        // Do not pin the current page or carry an opacity certificate into
        // a future transition. Preparation never presents these images.
        inputs.animations.removeAll()
        inputs.opaqueAnimations.removeAll()
        inputs.insertedMotion = nil
        // Never update the live face tracker with a different instant.
        inputs.cameraBeauty = nil
        resources = inputs
        destinationPixelSize = job.destinationPixelSize
        colorProfile = job.colorProfile
        colorContract = job.colorContract
    }
}

extension SharedPreviewEngine {
    /// This is preparation, not another offscreen video render. Apple's API
    /// compiles kernels and reserves volatile intermediates in the same context
    /// the next visible frames use. Only one graph runs per idle turn; there is
    /// no GPU wait and no retained collection of high-resolution output frames.
    nonisolated func scheduleEffectPreparation(
        for job: PreviewRenderJob,
        context: CIContext,
        device: MTLDevice
    ) {
        pendingEffectPreparation = nil
        guard job.isPausedFrame, !job.effectPrewarmPlans.isEmpty else { return }
        let snapshot = PreviewEffectPreparation(job)
        pendingEffectPreparation = snapshot
        scheduleNextEffect(snapshot, context: context, device: device, index: 0)
    }

    private func scheduleNextEffect(_ job: PreviewEffectPreparation, context: CIContext, device: MTLDevice, index: Int) {
        guard index < job.effectPrewarmPlans.count else {
            pendingEffectPreparation = nil
            return
        }
        renderQueue.asyncAfter(deadline: .now() + 0.12) { [weak self, weak job] in
            guard let self, let job, self.pendingEffectPreparation === job else { return }
            self.pendingEffectPreparation = nil
            guard job.generation == self.renderGeneration,
                  job.presentationEpochID == self.presentationEpochID,
                  self.queueColorContract == job.colorContract else { return }
            let plan = job.effectPrewarmPlans[index]
            let signature = PreviewEffectPrewarmSignature(
                plan: plan, resources: job.resources, size: job.destinationPixelSize)
            if !self.queuePreparedEffectSignatures.contains(signature) {
                // Bound metadata too. Changing many effects must not grow a
                // lifetime history of graph signatures in the preview view.
                if self.queuePreparedEffectSignatures.count >= 16 {
                    self.queuePreparedEffectSignatures.removeAll(keepingCapacity: true)
                }
                if Self.prepareEffect(plan: plan, job: job, context: context, device: device,
                                      isCurrent: {
                    job.generation == self.renderGeneration
                        && job.presentationEpochID == self.presentationEpochID
                }) {
                    self.queuePreparedEffectSignatures.insert(signature)
                }
            }
            self.pendingEffectPreparation = job
            self.scheduleNextEffect(job, context: context, device: device, index: index + 1)
        }
    }

    /// A main-track HTML page replaces the decoder entirely. Warm the
    /// recording's NV12 graph before the first frame back, without seeking
    /// the player, retaining a drawable or blocking its display queue.
    nonisolated static func prepareRecordingReturn(
        after slice: TimelineMediaSlice, source: PreviewPlaybackSource,
        provider: @escaping SharedPreviewPlaybackFrameProvider, job: PreviewRenderJob,
        context: CIContext, device: MTLDevice
    ) -> Task<Void, Never>? {
        let time = slice.outputEnd
        guard time < source.metadata.plan.outputDuration,
              PreviewMotionBudget.canPrefetch(thermalState: ProcessInfo.processInfo.thermalState,
                                              lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { return nil }
        let frame = source.metadata.frame(at: time)
        guard let next = frame.screenSlice, next.media == nil else { return nil }
        let tick = EditorPlaybackRenderTick(mediaGeneration: source.generation,
            discontinuityID: source.discontinuityID, outputTime: time,
            itemTime: CMTime(seconds: time, preferredTimescale: 60_000),
            cameraIsAvailable: frame.cameraSlice != nil, isPlaying: true, sourceFrame: frame)
        let snapshot = PreviewEffectPreparation(job)
        return Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            let plan = provider(tick).renderPlan
            guard plan.scene.insertedMotion == nil, plan.scene.color == snapshot.colorContract,
                  !Task.isCancelled else { return }
            _ = prepareEffect(plan: plan, job: snapshot, context: context, device: device,
                              isCurrent: { !Task.isCancelled })
        }
    }

    nonisolated private static func prepareEffect(
        plan: FrameRenderPlan,
        job: PreviewEffectPreparation,
        context: CIContext,
        device: MTLDevice,
        isCurrent: () -> Bool
    ) -> Bool {
        var resources = job.resources
        if plan.scene.insertedMotion != nil {
            resources.insertedMotion = previewMotionSample
        } else if job.fromMotion, let screen = previewRecordingSample {
            resources.screen = screen
            if plan.scene.cursor != nil { resources.cursor = previewMotionSample }
        }
        if !plan.scene.animations.isEmpty {
            // Only the texture type and compositing branches matter to the
            // compiler. Reuse a tiny sRGB sample instead of asking WebKit
            // for a future frame or allocating a full-size placeholder.
            for animation in plan.scene.animations {
                resources.animations[animation.id] = previewMotionSample
            }
        }
        guard let rendered = SharedPreviewFramePipeline.render(plan: plan, resources: resources),
              isCurrent() else { return false }
        let width = max(Int(job.destinationPixelSize.width.rounded()), 2)
        let height = max(Int(job.destinationPixelSize.height.rounded()), 2)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor), isCurrent() else { return false }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let image = previewDestinationImage(rendered, canvasSize: plan.scene.canvasSize, bounds: bounds)
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = job.colorProfile.outputColorSpace
        destination.isFlipped = true
        do {
            try context.prepareRender(image, from: bounds, to: destination, at: .zero)
            return true
        } catch {
            return false // Visible rendering remains the fallback and retries.
        }
    }

    private static let previewRecordingSample: CIImage? = {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, 32, 18, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  options, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        return CIImage(cvPixelBuffer: buffer)
    }()

    private static let previewMotionSample: CIImage? = {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CIImage(bitmapData: Data(repeating: 0, count: 32 * 18 * 4),
                       bytesPerRow: 32 * 4, size: CGSize(width: 32, height: 18),
                       format: .BGRA8, colorSpace: space)
    }()

    nonisolated static func previewDestinationImage(
        _ image: CIImage, canvasSize: CompositionSize, bounds: CGRect
    ) -> CIImage {
        let scaleX = bounds.width / max(canvasSize.width, 2)
        let scaleY = bounds.height / max(canvasSize.height, 2)
        if scaleX < 1, scaleY < 1 {
            return image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scaleY,
                kCIInputAspectRatioKey: scaleX / max(scaleY, 0.000_1),
            ])
        }
        return image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
    }
}
