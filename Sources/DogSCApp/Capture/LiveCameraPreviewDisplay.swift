import AppKit
import AVFoundation

/// A Dock animation can change a screen's visible frame without moving the
/// preview to another display. Keep rendering through those notifications.
@MainActor
final class LiveCameraPreviewDisplay: NSObject {
    let container = CALayer()
    private var layer: AVSampleBufferDisplayLayer?
    private var replacement: AVSampleBufferDisplayLayer?
    private weak var window: NSWindow?
    private var displayID: UInt32?
    private let sink: ImmediateCameraPreviewFrameSink
    private let gravity: AVLayerVideoGravity

    init(sink: ImmediateCameraPreviewFrameSink, gravity: AVLayerVideoGravity) {
        self.sink = sink
        self.gravity = gravity
    }

    func observe(_ window: NSWindow?) {
        if let window, self.window === window, layer != nil {
            screenChanged()
            return
        }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        self.window = window
        displayID = window?.screen.flatMap(AppKitCaptureDisplayResolver.displayID(for:))
        guard let window else {
            for display in [replacement, layer].compactMap({ $0 }) {
                sink.detach(display.sampleBufferRenderer)
                display.removeFromSuperlayer()
                display.flushAndRemoveImage()
            }
            replacement = nil
            layer = nil
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
            name: NSWindow.didChangeScreenNotification, object: window)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshSurface),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        refreshSurface()
    }

    @objc private func screenChanged() {
        // A window can briefly have no screen while it is being moved.
        guard let screen = window?.screen, let id = AppKitCaptureDisplayResolver.displayID(for: screen),
              id != displayID else { return }
        let moved = displayID != nil
        displayID = id
        if moved { refreshSurface() }
    }

    @objc private func refreshSurface() {
        guard window != nil else { return }
        // The renderer also recovers from decoder failures at enqueue time.
        // Older systems can't report the first frame, so keep the live layer.
        if #unavailable(macOS 14.4), layer != nil { return }
        let display = AVSampleBufferDisplayLayer()
        display.videoGravity = gravity
        display.frame = container.bounds
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if #available(macOS 14.4, *), let layer {
            // A real Space/display change may replace the WindowServer surface.
            // Leave the last picture on top until a fresh frame is ready below it.
            if let replacement {
                NotificationCenter.default.removeObserver(self,
                    name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: replacement)
                replacement.removeFromSuperlayer()
            }
            replacement = display
            container.insertSublayer(display, below: layer)
            NotificationCenter.default.addObserver(self, selector: #selector(frameReadinessChanged),
                name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: display)
        } else {
            container.addSublayer(display)
            layer = display
        }
        CATransaction.commit()
        sink.attach(display.sampleBufferRenderer)
    }

    @objc nonisolated private func frameReadinessChanged() {
        Task { @MainActor [weak self] in self?.showReplacementIfReady() }
    }

    private func showReplacementIfReady() {
        guard #available(macOS 14.4, *), let replacement, replacement.isReadyForDisplay else { return }
        NotificationCenter.default.removeObserver(self,
            name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: replacement)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeFromSuperlayer()
        layer = replacement
        self.replacement = nil
        CATransaction.commit()
    }
}
