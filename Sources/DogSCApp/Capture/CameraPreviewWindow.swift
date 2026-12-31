import AppKit
import AVFoundation
import CoreMedia

enum RecordingCameraPreviewScalePolicy {
    static func correctionScale(sourceWidth: Int, sourceHeight: Int) -> CGFloat {
        guard sourceWidth > 0, sourceHeight > 0, sourceHeight > sourceWidth else {
            return 1
        }
        return CGFloat(sourceHeight) / CGFloat(sourceWidth) * 1.04
    }
}

final class ImmediateCameraPreviewFrameSink: @unchecked Sendable {
    private struct PendingFrame: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
    }

    private let lock = NSLock()
    private let renderQueue = DispatchQueue(
        label: "cn.laogou.dogsc.camera-preview-renderer",
        qos: .userInteractive
    )
    private var renderer: AVSampleBufferVideoRenderer?
    private var pendingFrame: PendingFrame?
    private var drainIsScheduled = false

    var isAttached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return renderer != nil
    }

    func attach(_ renderer: AVSampleBufferVideoRenderer?) {
        lock.lock()
        self.renderer = renderer
        if renderer == nil {
            pendingFrame = nil
        }
        lock.unlock()
    }

    func detach(_ previous: AVSampleBufferVideoRenderer) {
        lock.lock()
        defer { lock.unlock() }
        guard renderer === previous else { return }
        renderer = nil
        pendingFrame = nil
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        var shouldScheduleDrain = false
        lock.lock()
        if renderer != nil {
            pendingFrame = PendingFrame(sampleBuffer: sampleBuffer)
            if !drainIsScheduled {
                drainIsScheduled = true
                shouldScheduleDrain = true
            }
        }
        lock.unlock()

        guard shouldScheduleDrain else { return }
        renderQueue.async { [weak self] in
            self?.drainNewestFrames()
        }
    }

    private func drainNewestFrames() {
        while true {
            lock.lock()
            guard let renderer, let pendingFrame else {
                self.pendingFrame = nil
                drainIsScheduled = false
                lock.unlock()
                return
            }
            self.pendingFrame = nil
            lock.unlock()

            autoreleasepool {
                display(pendingFrame.sampleBuffer, using: renderer)
            }
        }
    }

    private func display(
        _ sampleBuffer: CMSampleBuffer,
        using renderer: AVSampleBufferVideoRenderer
    ) {
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
        }
        guard renderer.isReadyForMoreMediaData else { return }
        guard let displaySample = Self.displaySampleBuffer(copying: sampleBuffer) else {
            return
        }
        renderer.enqueue(displaySample)
    }

    static func displaySampleBuffer(
        copying sampleBuffer: CMSampleBuffer
    ) -> CMSampleBuffer? {
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(
            allocator: nil,
            sampleBuffer: sampleBuffer,
            sampleBufferOut: &copy
        ) == noErr,
        let copy else { return nil }
        markForImmediateDisplay(copy)
        return copy
    }

    private static func markForImmediateDisplay(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 else { return }
        let rawDictionary = CFArrayGetValueAtIndex(attachments, 0)
        let dictionary = unsafeBitCast(rawDictionary, to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }
}

extension Notification.Name {
    static let recordingCameraPreviewVisibilityDidChange = Notification.Name("DogSC.recordingCameraPreviewVisibilityDidChange")
}

@MainActor
final class CameraPreviewWindowController: NSObject {
    let frameSink = ImmediateCameraPreviewFrameSink()
    private var panel: CameraPreviewPanel?
    private var presentationGeneration = 0
    private var hasPositionedPanel = false
    private var mirrored = UserDefaults.standard.object(forKey: "recording.camera-mirrored") as? Bool ?? true
    func setMirrored(_ value: Bool) {
        mirrored = value
        (panel?.contentView as? CameraPreviewSurface)?.mirrored = value
        panel?.contentView?.needsLayout = true
    }
    private var sourceAspectRatio: CGFloat?
    private var sourcePixelSize: CGSize?
    private enum Request { case hidden, connecting(String), live }
    private var request: Request = .hidden
    private var previewEnabled = RecordingDefaults().showsCameraPreview

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(shapeChanged),
            name: .recordingCameraPreviewShapeDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged),
            name: .recordingCameraPreviewVisibilityDidChange, object: nil)
    }

    @objc private func shapeChanged() { applyPreferredShapeToPanel() }

    @objc private func visibilityChanged() {
        previewEnabled = RecordingDefaults().showsCameraPreview
        guard previewEnabled else {
            suspendPanel()
            return
        }
        switch request {
        case .hidden: break
        case let .connecting(name): showConnecting(deviceName: name)
        case .live: showPreview()
        }
    }

    func showConnecting(deviceName: String) {
        request = .connecting(deviceName)
        guard previewEnabled else { return }
        presentationGeneration += 1
        let panel = preparedPanel()
        (panel.contentView as? CameraPreviewSurface)?.showConnecting(
            deviceName: deviceName
        )
        present(panel)
    }

    func showPreview() {
        request = .live
        guard previewEnabled else { return }
        presentationGeneration += 1
        let panel = preparedPanel()
        (panel.contentView as? CameraPreviewSurface)?.showPreview()
        present(panel)
    }

    func showDisconnected(deviceName: String) {
        request = .hidden
        guard previewEnabled else { return }
        presentationGeneration += 1
        let generation = presentationGeneration
        let panel = preparedPanel()
        (panel.contentView as? CameraPreviewSurface)?.showDisconnected(
            deviceName: deviceName
        )
        present(panel)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.hide()
        }
    }

    func hide() {
        request = .hidden
        suspendPanel()
    }

    private func suspendPanel() {
        presentationGeneration += 1
        (panel?.contentView as? CameraPreviewSurface)?.suspendPreview()
        panel?.orderOut(nil)
    }

    func updateSourceSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        sourcePixelSize = CGSize(width: width, height: height)
        sourceAspectRatio = CGFloat(width) / CGFloat(height)
        (panel?.contentView as? CameraPreviewSurface)?.updateSourceSize(
            width: width,
            height: height
        )
        applyPreferredShapeToPanel()
    }

    func releaseResources() {
        request = .hidden
        presentationGeneration += 1
        guard let panel else {
            frameSink.attach(nil)
            return
        }
        (panel.contentView as? CameraPreviewSurface)?.releaseResources()
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        self.panel = nil
        hasPositionedPanel = false
        frameSink.attach(nil)
    }

    private func preparedPanel() -> CameraPreviewPanel {
        let panel = panel ?? makePanel()
        self.panel = panel
        applyPreferredShape(to: panel)
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
        return panel
    }

    private func present(_ panel: CameraPreviewPanel) {
        if !hasPositionedPanel {
            position(panel)
            hasPositionedPanel = true
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> CameraPreviewPanel {
        let size = CGSize(width: 240, height: 240)
        let panel = CameraPreviewPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.identifier = cameraPreviewWindowIdentifier
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        panel.sharingType = .readOnly
        panel.isMovableByWindowBackground = true
        let surface = CameraPreviewSurface(
            frame: CGRect(origin: .zero, size: size),
            frameSink: frameSink
        )
        surface.mirrored = mirrored
        surface.autoresizingMask = [.width, .height]
        panel.contentView = surface
        return panel
    }

    private func applyPreferredShapeToPanel() {
        guard let panel else { return }
        let previousCentre = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        applyPreferredShape(to: panel)
        var frame = panel.frame
        frame.origin = CGPoint(
            x: previousCentre.x - frame.width / 2,
            y: previousCentre.y - frame.height / 2
        )
        panel.setFrame(frame, display: true)
    }

    private func applyPreferredShape(to panel: CameraPreviewPanel) {
        let shape = AppPreferences.recordingCameraPreviewShape
        let bubble: CGSize
        switch shape {
        case .circle, .roundedSquare:
            bubble = CGSize(width: 240, height: 240)
        case .sourceAspect:
            let longEdge: CGFloat = 288
            let aspect = max(sourceAspectRatio ?? 16 / 9, 0.01)
            bubble = aspect >= 1
                ? CGSize(width: longEdge, height: longEdge / aspect)
                : CGSize(width: longEdge * aspect, height: longEdge)
        }
        let margin = CameraPreviewSurface.margin
        let size = CGSize(width: bubble.width + margin * 2, height: bubble.height + margin * 2)
        if abs(panel.frame.width - size.width) > 0.5
            || abs(panel.frame.height - size.height) > 0.5 {
            panel.setContentSize(size)
        }
        if let surface = panel.contentView as? CameraPreviewSurface {
            surface.frame = CGRect(origin: .zero, size: size)
            if let sourcePixelSize {
                surface.updateSourceSize(
                    width: Int(sourcePixelSize.width),
                    height: Int(sourcePixelSize.height)
                )
            }
            surface.apply(shape: shape)
            surface.layoutSubtreeIfNeeded()
        }
    }

    private func position(_ panel: NSPanel) {
        let recorderScreen = NSApplication.shared.windows.first(where: {
            $0.identifier == recorderMainWindowIdentifier
        })?.screen
        guard let visibleFrame = recorderScreen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        else { return }
        var frame = panel.frame
        frame.origin = CGPoint(
            x: visibleFrame.maxX - frame.width - 24,
            y: visibleFrame.midY - frame.height / 2
        )
        panel.setFrame(frame, display: false)
    }
}

private final class CameraPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CameraPreviewSurface: NSView {
    var mirrored = true
    private let previewDisplay: LiveCameraPreviewDisplay
    private var previewLayer: CALayer { previewDisplay.container }
    private let statusView = NSView()
    private let statusSpinner = ActivityRing.Ring()
    private let statusTitle = NSTextField(labelWithString: "")
    private var statusTitleKey = ""
    private var languageBinding: AppLanguageBinding?
    private let statusDeviceName = NSTextField(labelWithString: "")
    private var previewShape = AppPreferences.recordingCameraPreviewShape
    private var sourceSize: CGSize?
    private let apertureMaskLayer = CAShapeLayer()
    private let apertureBorderLayer = CAShapeLayer()
    private let videoClipLayer = CALayer()
    static let margin: CGFloat = 12

    init(
        frame frameRect: NSRect,
        frameSink: ImmediateCameraPreviewFrameSink
    ) {
        previewDisplay = LiveCameraPreviewDisplay(sink: frameSink, gravity: .resizeAspectFill)
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = apertureMaskLayer
        apertureMaskLayer.fillColor = NSColor.black.cgColor
        apertureBorderLayer.fillColor = NSColor.clear.cgColor
        apertureBorderLayer.strokeColor = NSColor.white.withAlphaComponent(0.22).cgColor
        apertureBorderLayer.lineWidth = 1
        layer?.addSublayer(apertureBorderLayer)
        videoClipLayer.masksToBounds = true
        videoClipLayer.cornerCurve = .circular
        videoClipLayer.addSublayer(previewLayer)
        layer?.insertSublayer(videoClipLayer, below: apertureBorderLayer)

        statusView.wantsLayer = true
        statusView.layer?.backgroundColor = SkyInk.raised.withAlphaComponent(0.94).cgColor
        statusView.isHidden = true
        addSubview(statusView)

        statusSpinner.setAccessibilityElement(false)
        statusView.addSubview(statusSpinner)

        statusTitle.alignment = .center
        statusTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        statusTitle.textColor = SkyInk.title
        statusView.addSubview(statusTitle)

        statusDeviceName.alignment = .center
        statusDeviceName.font = .systemFont(ofSize: 11, weight: .medium)
        statusDeviceName.textColor = SkyInk.title.withAlphaComponent(0.58)
        statusDeviceName.lineBreakMode = .byTruncatingMiddle
        statusView.addSubview(statusDeviceName)
        languageBinding = AppLanguageBinding { [weak self] in
            guard let self else { return }
            self.statusTitle.stringValue = appLocalized(self.statusTitleKey)
            self.needsLayout = true
        }
    }

    func suspendPreview() {
        statusSpinner.stop()
        previewDisplay.observe(nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            statusView.layer?.backgroundColor = SkyInk.raised.withAlphaComponent(0.94).cgColor
            CATransaction.commit()
        }
    }

    func releaseResources() {
        suspendPreview()
        previewLayer.removeFromSuperlayer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { true }

    func showConnecting(deviceName: String) {
        suspendPreview()
        statusTitleKey = "正在连接"
        statusTitle.stringValue = appLocalized(statusTitleKey)
        statusDeviceName.stringValue = deviceName
        statusSpinner.isHidden = false
        statusSpinner.show(color: SkyInk.focus, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        statusView.isHidden = false
        needsLayout = true
    }

    func showDisconnected(deviceName: String) {
        suspendPreview()
        statusTitleKey = "设备已断开"
        statusTitle.stringValue = appLocalized(statusTitleKey)
        statusDeviceName.stringValue = deviceName
        statusSpinner.stop()
        statusSpinner.isHidden = true
        statusView.isHidden = false
        needsLayout = true
    }

    func showPreview() {
        previewDisplay.observe(window)
        statusSpinner.stop()
        statusView.isHidden = true
        needsLayout = true
    }

    func apply(shape: RecordingCameraPreviewShape) {
        previewShape = shape
        needsLayout = true
    }

    func updateSourceSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        sourceSize = CGSize(width: width, height: height)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let aperture = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        let aperturePath = Self.aperturePath(
            shape: previewShape,
            bounds: aperture
        )
        let viewport = CGRect(origin: .zero, size: aperture.size)
        let overscan: CGFloat = 1.1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        apertureMaskLayer.frame = bounds
        apertureMaskLayer.path = aperturePath
        apertureBorderLayer.frame = bounds
        apertureBorderLayer.path = Self.aperturePath(
            shape: previewShape,
            bounds: aperture.insetBy(dx: 0.5, dy: 0.5)
        )
        videoClipLayer.frame = aperture
        switch previewShape {
        case .circle: videoClipLayer.cornerRadius = min(aperture.width, aperture.height) / 2
        case .roundedSquare: videoClipLayer.cornerRadius = 42
        case .sourceAspect: videoClipLayer.cornerRadius = min(28, min(aperture.width, aperture.height) * 0.16)
        }
        previewLayer.bounds = CGRect(origin: .zero, size: viewport.size)
        previewLayer.position = CGPoint(x: viewport.midX, y: viewport.midY)
        let sourceWidth = Int(sourceSize?.width ?? 0)
        let sourceHeight = Int(sourceSize?.height ?? 0)
        let fillScale = RecordingCameraPreviewScalePolicy.correctionScale(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight
        )
        previewLayer.setAffineTransform(
            CGAffineTransform(scaleX: (mirrored ? -fillScale : fillScale) * overscan, y: fillScale * overscan)
        )
        CATransaction.commit()

        statusView.frame = aperture
        statusView.layer?.cornerRadius = 0
        let centerY = aperture.height / 2
        if statusSpinner.isHidden {
            statusTitle.frame = CGRect(
                x: 22,
                y: centerY - 4,
                width: aperture.width - 44,
                height: 22
            )
        } else {
            statusSpinner.frame = CGRect(
                x: aperture.width / 2 - 9,
                y: centerY + 24,
                width: 18,
                height: 18
            )
            statusTitle.frame = CGRect(
                x: 22,
                y: centerY - 8,
                width: aperture.width - 44,
                height: 22
            )
        }
        statusDeviceName.frame = CGRect(
            x: 30,
            y: centerY - 31,
            width: aperture.width - 60,
            height: 18
        )
    }

    private static func aperturePath(
        shape: RecordingCameraPreviewShape,
        bounds: CGRect
    ) -> CGPath {
        switch shape {
        case .circle:
            return CGPath(ellipseIn: bounds, transform: nil)
        case .roundedSquare:
            return CGPath(
                roundedRect: bounds,
                cornerWidth: 42,
                cornerHeight: 42,
                transform: nil
            )
        case .sourceAspect:
            let radius = min(28, min(bounds.width, bounds.height) * 0.16)
            return CGPath(
                roundedRect: bounds,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
        }
    }
}
