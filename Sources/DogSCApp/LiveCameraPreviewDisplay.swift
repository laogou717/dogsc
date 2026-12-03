import AppKit
import AVFoundation

/// WindowServer can replace the display surface even when a floating camera
/// panel stays visible across Spaces. The capture session and file writer
/// outlive these presentation-only layers.
@MainActor
final class LiveCameraPreviewDisplay: NSObject {
    let container = CALayer()
    private var layer: AVSampleBufferDisplayLayer?
    private weak var window: NSWindow?
    private let sink: ImmediateCameraPreviewFrameSink
    private let gravity: AVLayerVideoGravity

    init(sink: ImmediateCameraPreviewFrameSink, gravity: AVLayerVideoGravity) {
        self.sink = sink
        self.gravity = gravity
    }

    func observe(_ window: NSWindow?) {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        self.window = window
        guard let window else {
            retireLayer()
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
            name: NSWindow.didChangeScreenNotification, object: window)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        displayChanged()
    }

    @objc private func displayChanged() {
        retireLayer()
        guard window != nil else { return }
        // A floating panel can still be on screen while AppKit reports it as
        // occluded during a Space change. Keep delivering live camera frames.
        let display = AVSampleBufferDisplayLayer()
        display.videoGravity = gravity
        display.frame = container.bounds
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.addSublayer(display)
        CATransaction.commit()
        layer = display
        sink.attach(display.sampleBufferRenderer)
    }

    private func retireLayer() {
        guard let layer else { return }
        sink.detach(layer.sampleBufferRenderer)
        layer.flushAndRemoveImage()
        layer.removeFromSuperlayer()
        self.layer = nil
    }
}
