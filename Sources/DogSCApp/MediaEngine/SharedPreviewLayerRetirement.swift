import AppKit
import CoreImage
import Metal
import QuartzCore

extension SharedRenderedPreviewNSView {
    static func makePreviewMetalLayer() -> CAMetalLayer {
        let result = CAMetalLayer()
        configurePreviewMetalLayer(result)
        return result
    }

    static func configurePreviewMetalLayer(_ layer: CAMetalLayer) {
        if layer.device == nil {
            layer.device = MTLCreateSystemDefaultDevice()
        }
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 3
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.contentsGravity = .resizeAspect
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
    }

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

    func installPreviewBackingLayerIfNeeded() {
        engine.mailbox.nextRetirement()
        if !wantsLayer {
            wantsLayer = true
        }
        guard let previewLayer = layer as? CAMetalLayer else { return }

        Self.configurePreviewMetalLayer(previewLayer)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.masksToBounds = true
        CATransaction.commit()
    }
}
