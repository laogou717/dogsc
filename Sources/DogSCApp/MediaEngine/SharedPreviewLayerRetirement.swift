import AppKit
import CoreImage
import Metal
import QuartzCore

/// Keep the cross-queue boundary weak so a retirement request cannot extend
/// the life of a dismantled editor surface. The display driver owns drawable
/// acquisition; the render queue owns the GPU clear and presentation.
final class PreviewLayerRetirementRequest: @unchecked Sendable {
    weak var layer: CAMetalLayer?
    let generation: UInt64

    init(layer: CAMetalLayer, generation: UInt64) {
        self.layer = layer
        self.generation = generation
    }
}

/// AppKit owns surface lifetime. GPU retirement runs on the render queue,
/// then returns a guarded, one-time teardown notification to the view.
extension SharedRenderedPreviewNSView {
    static func makePreviewMetalLayer() -> CAMetalLayer {
        // Keep CAMetalLayer's default three drawables. Reapplying even that
        // same count to a live layer can raise an exception on resume (#63).
        let result = CAMetalLayer()
        configurePreviewMetalLayer(result)
        return result
    }

    /// Applies the complete Metal configuration to a preview layer. Besides
    /// the initial `makeBackingLayer()` creation, this repairs a backing layer
    /// that survived background retirement: AppKit re-attaches the same layer
    /// object when `wantsLayer` turns back on instead of calling
    /// `makeBackingLayer()` again, so the layer returns with the `nil` device
    /// and 2×2 retirement drawable left by
    /// `finalizePreviewBackingLayerRetirement`. Without this repair every
    /// render bails on the missing device and the restored window stays black.
    static func configurePreviewMetalLayer(_ layer: CAMetalLayer) {
        if layer.device == nil {
            layer.device = MTLCreateSystemDefaultDevice()
        }
        layer.pixelFormat = .bgra8Unorm
        // Core Image must be allowed to render into the texture.
        layer.framebufferOnly = false
        // The display link schedules the work. Synchronize presentation as
        // well: an unsynchronized drawable can complete on the GPU and be
        // replaced before WindowServer shows it, especially on large layers.
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        // During a canvas shape change the old drawable may outlive its
        // original bounds for a display interval. Preserve the source geometry.
        layer.contentsGravity = .resizeAspect
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
    }

    /// A hidden CAMetalLayer still lets WindowServer retain its last presented
    /// IOSurfaces. On a 5K project that left two 53 MB drawables resident after
    /// minimising the editor, even after shrinking drawableSize and clearing
    /// the device. Ask AppKit to dismantle the backing layer it owns so the
    /// old queue can die after submitted buffers finish, without switching
    /// this view into runtime layer-hosting geometry.
    func suspendPreviewBackingLayer() {
        guard wantsLayer else { return }

        let retirementGeneration = engine.mailbox.nextRetirement()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let previewLayer = layer as? CAMetalLayer {
            previewLayer.isHidden = true
            let request = PreviewLayerRetirementRequest(
                layer: previewLayer,
                generation: retirementGeneration
            )
            // Queue the retirement behind all already-submitted preview work.
            // The same Metal command queue then guarantees the 2×2 drawable is
            // presented after every full-resolution frame, without blocking
            // AppKit's main thread while the GPU drains.
            engine.retire(request)
        } else {
            wantsLayer = false
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    func finalizePreviewBackingLayerRetirement(
        _ previewLayer: CAMetalLayer,
        generation: UInt64
    ) {
        guard PreviewLayerRetirementPolicy.shouldFinalize(
                  requestedGeneration: generation,
                  latestGeneration: previewRetirementGeneration,
                  isSuspended: presentationIsSuspended,
                  ownsRequestedLayer: layer === previewLayer
              ) else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.device = nil
        wantsLayer = false
        CATransaction.commit()
    }

    /// Re-enable AppKit's layer-backed lifecycle when the window returns.
    /// `makeBackingLayer()` creates a fresh Metal queue while AppKit remains
    /// responsible for its geometry and WindowServer registration.
    func installPreviewBackingLayerIfNeeded() {
        // Cancel an in-flight retirement before it can dismantle the layer the
        // returning foreground window is about to reuse.
        engine.mailbox.nextRetirement()
        if !wantsLayer {
            wantsLayer = true
        }
        guard let previewLayer = layer as? CAMetalLayer else { return }

        // A restored window can hand back the very layer that background
        // retirement stripped (`device = nil`, 2×2 drawable, hidden) instead
        // of a fresh `makeBackingLayer()` instance. Re-apply the full Metal
        // configuration so the first resumed render can acquire a real
        // drawable; `renderCurrentFrame()` restores the full drawable size.
        Self.configurePreviewMetalLayer(previewLayer)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.masksToBounds = true
        CATransaction.commit()
    }
}
