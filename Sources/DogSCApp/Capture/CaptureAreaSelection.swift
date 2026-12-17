import AppKit
import CoreText
import RecorderCore
import ScreenCaptureKit
import SwiftUI

@MainActor
final class CaptureAreaSelector {
    private var selectionWindow: NSWindow?
    private var recordingOverlayWindow: NSWindow?
    private var activeToken: CaptureSelectionToken?
    private var intent: CaptureSelectionIntent = .record
    private var completion: ((CaptureSelectionToken, CaptureAreaSelectionOutcome) -> Void)?
    private var escapeKeyMonitor: Any?
    private var activeDisplay: CaptureDisplayIdentity?
    private let transition = CaptureSelectionTransition()
    /// Set by the presenter; forwarded to the selection view so a settled
    /// drag publishes the area immediately.
    var onSelectionChanged: ((NormalizedRect) -> Void)?

    func start(
        on displayID: UInt32?,
        token: CaptureSelectionToken,
        intent: CaptureSelectionIntent = .record,
        initial: CaptureSelectionTarget? = nil,
        completion: @escaping (CaptureSelectionToken, CaptureAreaSelectionOutcome) -> Void,
        onSelectionChanged: ((NormalizedRect) -> Void)? = nil
    ) {
        cancel()
        hideRecordingOverlay()
        guard let screen = AppKitCaptureDisplayResolver.resolveScreen(requestedID: displayID),
              let resolvedDisplay = AppKitCaptureDisplayResolver.identity(for: screen) else {
            completion(token, .displayUnavailable(requestedID: displayID))
            return
        }

        activeToken = token
        self.intent = intent
        self.completion = completion
        activeDisplay = resolvedDisplay

        let view = CaptureAreaSelectionView(frame: CGRect(origin: .zero, size: screen.frame.size), intent: intent)
        view.onComplete = { [weak self] selection in
            self?.complete(with: selection, token: token)
        }
        view.onSelectionChanged = onSelectionChanged ?? self.onSelectionChanged

        let window = CaptureAreaSelectionWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        // Screen-relative NSWindow initialization can offset secondary displays.
        // Anchor both the window and its drawing canvas in the resolved screen.
        window.setFrame(screen.frame, display: false)
        window.isReleasedWhenClosed = false
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        if case let .area(id, _, rect) = initial, id == resolvedDisplay.id {
            view.restore(rect)
        }
        window.appearance = nil
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.level = CaptureWindowLevelPolicy.level(for: .selectionOverlay)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.sharingType = .readOnly
        self.escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self, weak view] event in
            guard event.keyCode == 53 else { return event }
            if !event.isARepeat, view?.cancelDrag() != true {
                self?.complete(with: nil, token: token)
            }
            return nil
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        selectionWindow = window
        transition.present(window)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }

    func cancel(preservingRetiringPanels: Bool = false) {
        if let activeToken { complete(with: nil, token: activeToken, animated: false) }
        if !preservingRetiringPanels { transition.finishImmediately() }
    }

    /// Keeps a valid selection's existing mask as the recording guide, without
    /// emitting a cancellation callback or waiting for the controls to fade.
    func dismissWithoutCompleting() {
        if !adoptSelectionForRecording() { closeSelection(animated: false) }
        transition.finishImmediately()
    }

    private func takeSelectionWindow() -> NSWindow? {
        activeToken = nil
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
        let retiringWindow = selectionWindow
        selectionWindow = nil
        completion = nil
        activeDisplay = nil
        return retiringWindow
    }

    private func closeSelection(animated: Bool) {
        guard let retiringWindow = takeSelectionWindow() else { return }
        (retiringWindow.contentView as? CaptureAreaSelectionView)?.prepareForRetirement()
        (retiringWindow as? CaptureAreaSelectionWindow)?.retiring = true
        transition.retire([retiringWindow], animated: animated)
    }

    private func adoptSelectionForRecording() -> Bool {
        guard let window = selectionWindow,
              let view = window.contentView as? CaptureAreaSelectionView,
              view.hasValidSelection else { return false }
        _ = takeSelectionWindow()
        (window as? CaptureAreaSelectionWindow)?.retiring = true
        window.ignoresMouseEvents = true
        window.makeFirstResponder(nil)
        window.resignKey()
        window.resignMain()
        transition.settlePresentation([window])
        window.level = CaptureWindowLevelPolicy.level(for: .recordingGuideOverlay)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        _ = view.beginRecordingHighlight()
        hideRecordingOverlay()
        recordingOverlayWindow = window
        return true
    }

    func showRecordingOverlay(selection: NormalizedRect, on displayID: UInt32?) {
        guard let screen = AppKitCaptureDisplayResolver.resolveScreen(requestedID: displayID) else {
            hideRecordingOverlay()
            return
        }
        if let window = recordingOverlayWindow,
           window.frame == screen.frame,
           let view = window.contentView as? CaptureAreaSelectionView,
           view.beginRecordingHighlight(selection: selection.constrained()) {
            window.orderFrontRegardless()
            return
        }
        hideRecordingOverlay()

        let view = CaptureAreaRecordingOverlayView(
            frame: CGRect(origin: .zero, size: screen.frame.size),
            selection: selection.constrained()
        )
        let window = CaptureAreaRecordingOverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        // Screen-relative NSWindow initialization can offset secondary displays.
        // Anchor both the window and its drawing canvas in the resolved screen.
        window.setFrame(screen.frame, display: false)
        window.isReleasedWhenClosed = false
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.level = CaptureWindowLevelPolicy.level(for: .recordingGuideOverlay)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .readOnly
        window.orderFrontRegardless()
        recordingOverlayWindow = window
    }

    func hideRecordingOverlay() {
        (recordingOverlayWindow?.contentView as? CaptureAreaSelectionView)?.prepareForRetirement()
        recordingOverlayWindow?.orderOut(nil)
        recordingOverlayWindow?.close()
        recordingOverlayWindow = nil
    }

    private func complete(
        with selection: NormalizedRect?,
        token: CaptureSelectionToken,
        animated: Bool = true
    ) {
        guard activeToken == token else { return }
        let completion = completion
        let display = activeDisplay
        if selection != nil, display != nil, intent == .record {
            if !adoptSelectionForRecording() { closeSelection(animated: false) }
        } else {
            closeSelection(animated: animated)
        }
        if let selection, let display {
            let result = CaptureAreaSelectionResult(
                display: display,
                rect: selection.constrained()
            )
            completion?(token, .selected(result))
        } else {
            completion?(token, .cancelled)
        }
    }
}

private final class CaptureAreaSelectionWindow: NSWindow {
    var retiring = false
    override var canBecomeKey: Bool { !retiring }
    override var canBecomeMain: Bool { !retiring }
}

private final class CaptureAreaRecordingOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class CaptureAreaRecordingOverlayView: NSView {
    private let selection: NormalizedRect

    init(frame frameRect: NSRect, selection: NormalizedRect) {
        self.selection = selection
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let selectedRect = CGRect(
            x: bounds.width * selection.x,
            y: bounds.height * (1 - selection.y - selection.height),
            width: bounds.width * selection.width,
            height: bounds.height * selection.height
        ).integral

        context.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        context.fill(bounds)
        context.clear(selectedRect)

        let borderRect = selectedRect.insetBy(dx: 1.5, dy: 1.5)
        context.setStrokeColor(captureSelectionAccentNSColor.withAlphaComponent(0.96).cgColor)
        context.setLineWidth(3)
        context.stroke(borderRect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.82).cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [7, 7])
        context.stroke(borderRect)
    }
}

final class CaptureAreaSelectionView: NSView {
    var onComplete: ((NormalizedRect?) -> Void)?
    /// Publishes a valid region as soon as the drag settles, while the
    /// selection's own toolbar remains responsible for starting capture.
    var onSelectionChanged: ((NormalizedRect) -> Void)?

    private enum AspectPreset: Int, CaseIterable {
        case free
        case landscape16x9
        case square
        case portrait9x16
        case landscape4x3

        var title: String {
            switch self {
            case .free: "自由"
            case .landscape16x9: "16:9"
            case .landscape4x3: "4:3"
            case .square: "1:1"
            case .portrait9x16: "9:16"
            }
        }

        var symbolName: String {
            switch self {
            case .free: "viewfinder"
            case .landscape16x9: "rectangle"
            case .landscape4x3: "rectangle.inset.filled"
            case .square: "square"
            case .portrait9x16: "rectangle.portrait"
            }
        }

        var ratio: CGFloat? {
            switch self {
            case .free: nil
            case .landscape16x9: 16 / 9
            case .landscape4x3: 4 / 3
            case .square: 1
            case .portrait9x16: 9 / 16
            }
        }
    }

    private enum ResizeHandle: CaseIterable {
        case bottomLeft
        case bottom
        case bottomRight
        case left
        case right
        case topLeft
        case top
        case topRight

        func point(in rect: CGRect) -> CGPoint {
            switch self {
            case .bottomLeft: CGPoint(x: rect.minX, y: rect.minY)
            case .bottom: CGPoint(x: rect.midX, y: rect.minY)
            case .bottomRight: CGPoint(x: rect.maxX, y: rect.minY)
            case .left: CGPoint(x: rect.minX, y: rect.midY)
            case .right: CGPoint(x: rect.maxX, y: rect.midY)
            case .topLeft: CGPoint(x: rect.minX, y: rect.maxY)
            case .top: CGPoint(x: rect.midX, y: rect.maxY)
            case .topRight: CGPoint(x: rect.maxX, y: rect.maxY)
            }
        }

        var isCorner: Bool {
            switch self {
            case .bottomLeft, .bottomRight, .topLeft, .topRight: true
            case .bottom, .left, .right, .top: false
            }
        }
    }

    private enum DragOperation {
        case create(anchor: CGPoint)
        case move(offset: CGPoint)
        case resize(handle: ResizeHandle, original: CGRect)
    }

    private let controlCard = CaptureSelectionCardView()
    private let presetSelection = AreaPresetSelectionView()
    private let escapeHintCard = CaptureSelectionCardView()
    private let escapeHintContent = EscapeHintContentView()
    private let controlDividers = (0..<3).map { _ in NSView() }
    private let widthCaption = NSTextField(labelWithString: appLocalized("宽"))
    private let heightCaption = NSTextField(labelWithString: appLocalized("高"))
    /// Width and height read as one value inside a single pill.
    private let sizeWell = NSView()
    private let widthField = VerticallyCenteredTextField()
    private let heightField = VerticallyCenteredTextField()
    private lazy var dimensionLinkButton = AreaDimensionLinkButton(
        target: self,
        action: #selector(toggleDimensionLink(_:))
    )
    private lazy var applySizeButton = AreaActionButton(
        title: "应用尺寸",
        primary: false,
        plain: true,
        target: self,
        action: #selector(applyManualSize(_:))
    )
    private lazy var cancelButton = AreaActionButton(
        title: "取消",
        primary: false,
        target: self,
        action: #selector(cancelSelection(_:))
    )
    private lazy var confirmButton = AreaActionButton(
        title: intent == .frame ? "选用区域" : "开始录制",
        primary: true,
        target: self,
        action: #selector(confirmSelection(_:))
    )
    private lazy var presetButtons: [AreaPresetButton] = AspectPreset.allCases.map { preset in
        let button = AreaPresetButton(title: preset.title, symbolName: preset.symbolName)
        button.tag = preset.rawValue
        button.target = self
        button.action = #selector(changeAspectPreset(_:))
        return button
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
        if !controlCard.isHidden {
            addCursorRect(controlCard.frame, cursor: .arrow)
        }
    }

    private var selectedPreset: AspectPreset = .free
    private var dimensionLinkEnabled = false
    private var dragOperation: DragOperation?
    private var dragBaseline: CGRect?
    private let intent: CaptureSelectionIntent
    private var selectionRect: CGRect?
    private var presentedSelectionRect: CGRect?
    private var presentedControlCardFrame: CGRect?
    private let sizeTransition = CaptureAreaSelectionMotion()
    private var visibleSelectionRect: CGRect? { presentedSelectionRect ?? selectionRect }
    private var acceptsSelectionInput = true
    private var recordingHighlight = false
    private let controlCardTransition = CaptureSelectionCardTransition()
    private var languageBinding: AppLanguageBinding?

    var hasValidSelection: Bool {
        selectionRect.map { $0.width >= 24 && $0.height >= 24 } ?? false
    }

    private var isCreatingSelection: Bool {
        guard let dragOperation else { return false }
        if case .create = dragOperation { return true }
        return false
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame frameRect: NSRect, intent: CaptureSelectionIntent = .record) {
        self.intent = intent
        super.init(frame: frameRect)
        configureControls()
    }

    required init?(coder: NSCoder) {
        intent = .record
        super.init(coder: coder)
        configureControls()
    }

    func restore(_ crop: NormalizedRect) {
        let rect = crop.constrained()
        selectionRect = CGRect(
            x: rect.x * bounds.width, y: (1 - rect.y - rect.height) * bounds.height,
            width: rect.width * bounds.width, height: rect.height * bounds.height
        )
        if !hasValidSelection { selectionRect = nil }
        updateSelectionUI()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshControlColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { refreshControlColors() }
    }

    private func refreshControlColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sizeWell.layer?.backgroundColor = RecorderStyle.chromeNSColor.withAlphaComponent(0.09).cgColor
            for divider in controlDividers {
                divider.layer?.backgroundColor = captureSelectionInkNSColor.withAlphaComponent(0.08).cgColor
            }
            for field in [widthField, heightField] {
                field.layer?.borderColor = captureSelectionInkNSColor.withAlphaComponent(0.08).cgColor
            }
            for caption in [widthCaption, heightCaption] {
                caption.textColor = captureSelectionInkNSColor.withAlphaComponent(0.65)
            }
            CATransaction.commit()
        }
        escapeHintContent.needsDisplay = true
        needsDisplay = true
    }

    private func configureControls() {
        wantsLayer = true

        [controlCard, escapeHintCard].forEach { card in
            card.useSelectionStyle(radius: RecorderStyle.cardRadius)
            addSubview(card)
        }
        sizeWell.wantsLayer = true
        sizeWell.layer?.cornerCurve = .continuous
        controlCard.addSubview(sizeWell)
        controlCard.addSubview(presetSelection)

        // The first screen is only the dimmed desktop and its central hint.
        // The toolbar becomes available after the user draws a valid region.
        controlCard.isHidden = true
        controlCard.alphaValue = 0
        controlDividers.forEach { divider in
            divider.wantsLayer = true
            controlCard.addSubview(divider)
        }

        presetButtons.forEach(controlCard.addSubview)
        updatePresetButtons()

        [widthCaption, heightCaption].forEach { caption in
            caption.font = .systemFont(ofSize: 11.5, weight: .medium)
            caption.alignment = .center
            caption.drawsBackground = false
            caption.backgroundColor = .clear
            controlCard.addSubview(caption)
        }

        [widthField, heightField].forEach { field in
            field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            field.alignment = .center
            field.textColor = captureSelectionInkNSColor
            field.backgroundColor = .clear
            field.isBezeled = false
            field.drawsBackground = false
            field.wantsLayer = true
            field.layer?.cornerRadius = 8
            field.layer?.borderWidth = 1
            field.focusRingType = .none
            field.target = self
            field.action = #selector(applyManualSize(_:))
            controlCard.addSubview(field)
        }
        widthField.placeholderString = appLocalized("宽度")
        heightField.placeholderString = appLocalized("高度")
        widthField.setAccessibilityLabel(appLocalized("录制区域宽度（像素）"))
        heightField.setAccessibilityLabel(appLocalized("录制区域高度（像素）"))

        controlCard.addSubview(dimensionLinkButton)
        updateDimensionLink()

        confirmButton.keyEquivalent = "\r"
        confirmButton.isEnabled = false
        cancelButton.setAccessibilityHelp(appLocalized("按 Esc 取消区域选择"))
        confirmButton.setAccessibilityHelp(appLocalized(intent == .frame ? "按 Return 选用区域" : "按 Return 开始录制"))
        [applySizeButton, cancelButton, confirmButton].forEach(controlCard.addSubview)

        escapeHintContent.kind = intent == .frame ? .frameArea : .area
        configureEscapeHint()
        languageBinding = AppLanguageBinding { [weak self] in self?.refreshLanguage() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
    }

    private func refreshLanguage() {
        widthCaption.stringValue = appLocalized("宽")
        heightCaption.stringValue = appLocalized("高")
        widthField.placeholderString = appLocalized("宽度")
        heightField.placeholderString = appLocalized("高度")
        widthField.setAccessibilityLabel(appLocalized("录制区域宽度（像素）"))
        heightField.setAccessibilityLabel(appLocalized("录制区域高度（像素）"))
        cancelButton.setAccessibilityHelp(appLocalized("按 Esc 取消区域选择"))
        confirmButton.setAccessibilityHelp(appLocalized(intent == .frame ? "按 Return 选用区域" : "按 Return 开始录制"))
        presetButtons.forEach { $0.refreshLanguage() }
        [applySizeButton, cancelButton, confirmButton].forEach { $0.refreshLanguage() }
        dimensionLinkButton.refreshLanguage()
        updateDimensionLink()
        escapeHintContent.refreshLanguage()
        // Refit the hint text only; never rewrite the user's dimension fields
        // or selection identity as part of a language change.
        needsLayout = true
        needsDisplay = true
    }

    private func configureEscapeHint() {
        escapeHintCard.addSubview(escapeHintContent)
    }

    func prepareForRetirement() {
        stopSizeTransition()
        acceptsSelectionInput = false
        onComplete = nil
        onSelectionChanged = nil
        dragOperation = nil
        controlCardTransition.stop()
        presetButtons.forEach { $0.isEnabled = false }
        [applySizeButton, cancelButton, confirmButton, dimensionLinkButton].forEach {
            $0.isEnabled = false
        }
        widthField.isEditable = false
        heightField.isEditable = false
    }

    func beginRecordingHighlight(selection: NormalizedRect? = nil) -> Bool {
        if let selection {
            selectionRect = CGRect(
                x: bounds.width * selection.x,
                y: bounds.height * (1 - selection.y - selection.height),
                width: bounds.width * selection.width,
                height: bounds.height * selection.height
            ).integral
        }
        guard let selectionRect, selectionRect.width >= 24, selectionRect.height >= 24 else {
            return false
        }
        if !recordingHighlight {
            prepareForRetirement()
            recordingHighlight = true
            escapeHintCard.isHidden = true
            if !controlCard.isHidden {
                controlCardTransition.show(controlCard, at: controlCard.frame)
                controlCardTransition.hide(controlCard)
            }
        }
        needsDisplay = true
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard acceptsSelectionInput else { return nil }
        let visibleFrame = controlCardTransition.visibleFrame(of: controlCard)
        if !controlCard.isHidden, visibleFrame.contains(point) {
            return controlCard.hitTest(CGPoint(
                x: point.x - visibleFrame.minX + controlCard.frame.minX,
                y: point.y - visibleFrame.minY + controlCard.frame.minY
            )) ?? self
        }
        // The initial hint is informational; drawing can begin through it.
        return self
    }

    override func layout() {
        super.layout()
        guard !recordingHighlight else { return }
        layoutControlCard(scale: controlCardScale)
        layoutEscapeHint(scale: interfaceScale)
    }

    @objc private func screenParametersDidChange(_ notification: Notification) {
        // A Dock move/resize must not leave a toolbar animation targeting the
        // old available area. The recording rectangle itself is unchanged.
        stopSizeTransition()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopSizeTransition() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Initial appearance and pointer drags follow the region immediately.
    /// Explicit size choices interpolate from the currently visible geometry.
    private func layoutControlCard(scale: CGFloat) {
        guard hasValidSelection, !isCreatingSelection, let selectionRect = visibleSelectionRect else {
            controlCardTransition.hide(controlCard, animated: false)
            controlCard.isHidden = true
            refreshControlHover()
            return
        }

        let target = presentedControlCardFrame ?? controlCardFrame(for: selectionRect, scale: scale)

        // One row on one surface: shapes, size, then the two actions. Nothing
        // is boxed or ruled off; the groups are told apart by spacing alone.
        let presetOrigins: [CGFloat] = [12, 60, 108, 156, 204]
        for (button, origin) in zip(presetButtons, presetOrigins) {
            button.frame = CGRect(
                x: origin * scale,
                y: 14 * scale,
                width: 46 * scale,
                height: 32 * scale
            )
            button.updateScale(scale)
        }
        presetSelection.frame = CGRect(origin: .zero, size: target.size)
        presetSelection.move(to: presetButtons[selectedPreset.rawValue].frame,
                             animated: !controlCard.isHidden)
        controlDividers.forEach { $0.isHidden = true }
        [widthCaption, heightCaption].forEach { $0.isHidden = true }
        // Typing a size and pressing Return applies it; no button is needed.
        applySizeButton.isHidden = true
        sizeWell.frame = CGRect(x: 262 * scale, y: 14 * scale, width: 172 * scale, height: 32 * scale)
        sizeWell.layer?.cornerRadius = 8 * scale
        widthField.frame = CGRect(x: 270 * scale, y: 14 * scale, width: 60 * scale, height: 28 * scale)
        dimensionLinkButton.frame = CGRect(x: 334 * scale, y: 16 * scale, width: 28 * scale, height: 28 * scale)
        heightField.frame = CGRect(x: 366 * scale, y: 14 * scale, width: 60 * scale, height: 28 * scale)
        cancelButton.frame = CGRect(x: 444 * scale, y: 8 * scale, width: 62 * scale, height: 44 * scale)
        confirmButton.frame = CGRect(x: 510 * scale, y: 8 * scale, width: 124 * scale, height: 44 * scale)

        controlCard.layer?.cornerRadius = RecorderStyle.cardRadius * scale
        controlCard.layer?.cornerCurve = .continuous
        controlCard.layer?.borderWidth = scale
        controlCard.layer?.shadowRadius = 22 * scale
        controlCard.layer?.shadowOffset = CGSize(width: 0, height: -10 * scale)
        widthCaption.font = .systemFont(ofSize: 11.5 * scale, weight: .medium)
        heightCaption.font = .systemFont(ofSize: 11.5 * scale, weight: .medium)
        widthField.font = .monospacedDigitSystemFont(ofSize: 14 * scale, weight: .semibold)
        heightField.font = .monospacedDigitSystemFont(ofSize: 14 * scale, weight: .semibold)
        widthField.layer?.cornerRadius = 8 * scale
        heightField.layer?.cornerRadius = 8 * scale
        widthField.layer?.borderWidth = 0
        heightField.layer?.borderWidth = 0
        [applySizeButton, cancelButton, confirmButton].forEach {
            $0.updateScale(scale)
        }
        dimensionLinkButton.updateScale(scale)
        controlCardTransition.show(controlCard, at: target)
        refreshControlHover()
        window?.invalidateCursorRects(for: self)
    }

    private func controlCardFrame(for rect: CGRect, scale: CGFloat) -> CGRect {
        CaptureAreaSelectionLayout.toolbarFrame(
            for: rect, in: controlsAvailableBounds, scale: scale
        )
    }

    private func refreshControlHover() {
        for case let button as CaptureSelectionNativeButton in controlCard.subviews {
            button.refreshCapturePointerState()
        }
    }

    private func stopSizeTransition(adoptingVisibleSelection: Bool = false) {
        sizeTransition.stop()
        if adoptingVisibleSelection, let presentedSelectionRect {
            selectionRect = presentedSelectionRect.integral
        }
        presentedSelectionRect = nil
        presentedControlCardFrame = nil
        needsLayout = true
        needsDisplay = true
    }

    private func transitionSelection(to target: CGRect, updateFields: Bool = true) {
        let start = visibleSelectionRect
        let cardStart = controlCard.frame
        stopSizeTransition()
        // The confirmed model always contains the final region. Intermediate
        // animation frames must never become the recorded crop on Return.
        selectionRect = target
        updateSelectionUI(updateFields: updateFields)
        guard let start, start != target, !controlCard.isHidden,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window else {
            layoutSubtreeIfNeeded()
            return
        }
        let cardTarget = controlCardFrame(for: target, scale: controlCardScale)
        sizeTransition.start(in: window) { [weak self] progress in
            guard let self else { return }
            func interpolate(_ from: CGRect, _ to: CGRect) -> CGRect {
                CGRect(x: from.minX + (to.minX - from.minX) * progress,
                       y: from.minY + (to.minY - from.minY) * progress,
                       width: from.width + (to.width - from.width) * progress,
                       height: from.height + (to.height - from.height) * progress)
            }
            self.presentedSelectionRect = progress < 1 ? interpolate(start, target) : nil
            self.presentedControlCardFrame = progress < 1 ? interpolate(cardStart, cardTarget) : nil
            self.needsLayout = true
            self.needsDisplay = true
            self.layoutSubtreeIfNeeded()
        }
    }

    private func layoutEscapeHint(scale: CGFloat) {
        let ready = hasValidSelection && dragOperation == nil
        escapeHintContent.showsStartShortcut = ready
        escapeHintCard.isHidden = dragOperation != nil
        let escapeHintWidth = escapeHintContent.preferredWidth(for: scale)
        let hintHeight: CGFloat = 44 * scale
        let available = controlsAvailableBounds
        var hintFrame = CGRect(
            x: available.midX - min(escapeHintWidth, available.width) / 2,
            y: available.midY - hintHeight / 2,
            width: min(escapeHintWidth, available.width),
            height: hintHeight
        )
        if ready, !controlCard.isHidden, let selection = visibleSelectionRect {
            // Never lay a hint over the area the user is inspecting. On a
            // full-display selection the toolbar alone is sufficient.
            let gap = 8 * scale
            let below = controlCard.frame.minY - hintHeight - gap
            let above = controlCard.frame.maxY + gap
            let candidate = controlCard.frame.midY < selection.midY ? below : above
            hintFrame.origin.x = min(max(controlCard.frame.midX - hintFrame.width / 2, available.minX), available.maxX - hintFrame.width)
            hintFrame.origin.y = candidate
            escapeHintCard.isHidden = !available.insetBy(dx: 0, dy: gap).contains(hintFrame)
                || hintFrame.intersects(selection) || hintFrame.intersects(controlCard.frame)
        }
        escapeHintCard.frame = hintFrame
        escapeHintCard.layer?.cornerRadius = 10 * scale
        escapeHintCard.layer?.cornerCurve = .continuous
        escapeHintContent.frame = escapeHintCard.bounds
        escapeHintContent.interfaceScale = scale
    }

    override func mouseDown(with event: NSEvent) {
        guard acceptsSelectionInput else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard controlCard.isHidden || !controlCardTransition.visibleFrame(of: controlCard).contains(point) else { return }

        // The logical destination of an in-flight preset animation is
        // the original selection if this new gesture is cancelled.
        dragBaseline = selectionRect
        stopSizeTransition(adoptingVisibleSelection: true)
        window?.makeFirstResponder(self)

        if event.modifierFlags.contains(.option) {
            selectionRect = nil
            dragOperation = .create(anchor: point)
        } else if let selectionRect,
           let handle = resizeHandle(near: point, rect: selectionRect) {
            dragOperation = .resize(handle: handle, original: selectionRect)
        } else if let selectionRect, selectionRect.contains(point) {
            dragOperation = .move(offset: CGPoint(
                x: point.x - selectionRect.minX,
                y: point.y - selectionRect.minY
            ))
        } else {
            selectionRect = nil
            dragOperation = .create(anchor: point)
        }
        updateSelectionUI()
        layoutSubtreeIfNeeded()
    }

    override func mouseDragged(with event: NSEvent) {
        guard acceptsSelectionInput, let dragOperation else { return }
        let point = convert(event.locationInWindow, from: nil)
        switch dragOperation {
        case .create(let anchor):
            selectionRect = selectionRect(
                from: anchor,
                to: point,
                constrainedAspect: selectedAspectRatio
            )
        case .move(let offset):
            guard let selectionRect else { return }
            let origin = CGPoint(
                x: min(max(point.x - offset.x, bounds.minX), bounds.maxX - selectionRect.width),
                y: min(max(point.y - offset.y, bounds.minY), bounds.maxY - selectionRect.height)
            )
            self.selectionRect = CGRect(origin: origin, size: selectionRect.size)
        case .resize(let handle, let original):
            selectionRect = resizedRect(original, handle: handle, to: point)
        }
        updateSelectionUI()
        layoutSubtreeIfNeeded()
    }

    override func mouseUp(with event: NSEvent) {
        guard acceptsSelectionInput, dragOperation != nil else { return }
        guard hasValidSelection else {
            _ = cancelDrag()
            return
        }
        dragOperation = nil
        dragBaseline = nil
        publishSelection()
    }

    /// Esc while holding the mouse ends the stroke, not the picker. The
    /// trailing drag/up events must not publish a stale or empty region.
    func cancelDrag() -> Bool {
        guard dragOperation != nil else { return false }
        selectionRect = dragBaseline
        dragOperation = nil
        dragBaseline = nil
        updateSelectionUI()
        layoutSubtreeIfNeeded()
        return true
    }

    private func publishSelection() {
        updateSelectionUI()
        layoutSubtreeIfNeeded()
        guard let rect = selectionRect, bounds.width > 0, bounds.height > 0 else { return }
        onSelectionChanged?(NormalizedRect(
            x: rect.minX / bounds.width,
            y: 1 - rect.maxY / bounds.height,
            width: rect.width / bounds.width,
            height: rect.height / bounds.height
        ))
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsSelectionInput else { return }
        if window?.firstResponder === self, dragOperation == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r":
                stopSizeTransition()
                selectionRect = nil
                updateSelectionUI()
                layoutSubtreeIfNeeded()
                return
            case let key? where key.count == 1 && "12345".contains(key):
                if !event.isARepeat, let index = Int(key) {
                    changeAspectPreset(presetButtons[index - 1])
                }
                return
            default: break
            }
        }
        if (123...126).contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           window?.firstResponder === self, hasValidSelection, dragOperation == nil {
            stopSizeTransition(adoptingVisibleSelection: true)
            guard let rect = selectionRect else { return }
            let scale = max(1, window?.backingScaleFactor ?? 1)
            let stride: CGFloat = (event.modifierFlags.contains(.shift) ? 10 : 1) / scale
            let dx: CGFloat = event.keyCode == 123 ? -stride : event.keyCode == 124 ? stride : 0
            let dy: CGFloat = event.keyCode == 125 ? -stride : event.keyCode == 126 ? stride : 0
            selectionRect = CGRect(x: min(max(rect.minX + dx, bounds.minX), bounds.maxX - rect.width),
                                   y: min(max(rect.minY + dy, bounds.minY), bounds.maxY - rect.height),
                                   width: rect.width, height: rect.height)
            publishSelection()
        } else if event.keyCode == 53 {
            if !event.isARepeat, !cancelDrag() { onComplete?(nil) }
        } else if event.keyCode == 36 || event.keyCode == 76 {
            confirmSelection(nil)
        } else if event.keyCode == 49, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  window?.firstResponder === self, hasValidSelection, dragOperation == nil {
            // Only the drawing canvas owns this shortcut. Space in a size
            // field or a focused native button retains its normal behavior.
            confirmSelection(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    @objc private func changeAspectPreset(_ sender: AreaPresetButton) {
        guard let preset = AspectPreset(rawValue: sender.tag) else { return }
        guard preset != selectedPreset else {
            refreshControlHover()
            return
        }
        selectedPreset = preset
        dimensionLinkEnabled = preset.ratio != nil
        updatePresetButtons()
        updateDimensionLink()
        if let aspect = preset.ratio {
            // 已有选区时保持其中心只改比例，避免整个选区跳走；
            // 还没有选区时按可用区域中心生成一个。
            let target = selectionRect.map { existing in
                aspectRect(aspect, preservingCenter: existing)
            } ?? centeredSelectionRect(aspect: aspect)
            transitionSelection(to: target)
        } else {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    /// Rebuilds the selection at the requested aspect ratio while keeping the
    /// current selection's center fixed (area preserved, then clamped to the
    /// screen bounds). Clamping uses the full bounds — not the "usable" area,
    /// which depends on the toolbar position that itself follows the selection.
    private func aspectRect(_ aspect: CGFloat, preservingCenter selection: CGRect) -> CGRect {
        let center = CGPoint(x: selection.midX, y: selection.midY)
        var width = sqrt(selection.width * selection.height * aspect)
        var height = width / aspect
        let maxWidth = bounds.width - 16
        let maxHeight = bounds.height - 16
        if width > maxWidth {
            width = maxWidth
            height = width / aspect
        }
        if height > maxHeight {
            height = maxHeight
            width = height * aspect
        }
        return CGRect(
            x: min(max(center.x - width / 2, bounds.minX + 8), bounds.maxX - width - 8),
            y: min(max(center.y - height / 2, bounds.minY + 8), bounds.maxY - height - 8),
            width: width,
            height: height
        ).integral
    }

    @objc private func toggleDimensionLink(_ sender: Any?) {
        dimensionLinkEnabled.toggle()
        updateDimensionLink()
    }

    @objc private func applyManualSize(_ sender: Any?) {
        guard let typedWidth = Int(widthField.stringValue),
              let typedHeight = Int(heightField.stringValue),
              typedWidth >= 64,
              typedHeight >= 64 else {
            NSSound.beep()
            return
        }

        var pixelWidth = typedWidth
        var pixelHeight = typedHeight
        if dimensionLinkEnabled, let aspect = selectedAspectRatio {
            pixelHeight = max(Int((CGFloat(pixelWidth) / aspect).rounded()), 64)
            heightField.stringValue = String(pixelHeight)
        } else {
            selectedPreset = .free
            updatePresetButtons()
        }

        pixelWidth = max(pixelWidth / 2 * 2, 64)
        pixelHeight = max(pixelHeight / 2 * 2, 64)
        let scale = max(window?.backingScaleFactor ?? 1, 1)
        let size = CGSize(
            width: CGFloat(pixelWidth) / scale,
            height: CGFloat(pixelHeight) / scale
        )
        guard size.width <= bounds.width, size.height <= bounds.height else {
            NSSound.beep()
            return
        }

        let preferredCenter = selectionRect.map {
            CGPoint(x: $0.midX, y: $0.midY)
        } ?? usableSelectionBounds.center
        let origin = CGPoint(
            x: min(max(preferredCenter.x - size.width / 2, bounds.minX), bounds.maxX - size.width),
            y: min(max(preferredCenter.y - size.height / 2, bounds.minY), bounds.maxY - size.height)
        )
        transitionSelection(to: CGRect(origin: origin, size: size), updateFields: false)
    }

    @objc private func confirmSelection(_ sender: Any?) {
        guard acceptsSelectionInput, dragOperation == nil else { return }
        stopSizeTransition()
        guard let rect = selectionRect,
              rect.width >= 24,
              rect.height >= 24,
              bounds.width > 0,
              bounds.height > 0 else {
            NSSound.beep()
            return
        }
        onComplete?(NormalizedRect(
            x: rect.minX / bounds.width,
            y: 1 - rect.maxY / bounds.height,
            width: rect.width / bounds.width,
            height: rect.height / bounds.height
        ))
    }

    @objc private func cancelSelection(_ sender: Any?) {
        onComplete?(nil)
    }

    private var selectedAspectRatio: CGFloat? { selectedPreset.ratio }

    private var usableSelectionBounds: CGRect {
        bounds.insetBy(dx: 24 * interfaceScale, dy: 24 * interfaceScale)
    }

    private func centeredSelectionRect(aspect: CGFloat) -> CGRect {
        let usable = usableSelectionBounds
        var width = usable.width * 0.72
        var height = width / aspect
        if height > usable.height * 0.78 {
            height = usable.height * 0.78
            width = height * aspect
        }
        return CGRect(
            x: usable.midX - width / 2,
            y: usable.midY - height / 2,
            width: width,
            height: height
        ).integral
    }

    private func selectionRect(
        from anchor: CGPoint,
        to point: CGPoint,
        constrainedAspect: CGFloat?
    ) -> CGRect {
        let horizontalDirection: CGFloat = point.x >= anchor.x ? 1 : -1
        let verticalDirection: CGFloat = point.y >= anchor.y ? 1 : -1
        let maximumWidth = horizontalDirection > 0
            ? bounds.maxX - anchor.x : anchor.x - bounds.minX
        let maximumHeight = verticalDirection > 0
            ? bounds.maxY - anchor.y : anchor.y - bounds.minY
        var width = min(abs(point.x - anchor.x), maximumWidth)
        var height = min(abs(point.y - anchor.y), maximumHeight)

        if let aspect = constrainedAspect, width > 0, height > 0 {
            if width / height > aspect {
                height = width / aspect
            } else {
                width = height * aspect
            }
            if width > maximumWidth {
                width = maximumWidth
                height = width / aspect
            }
            if height > maximumHeight {
                height = maximumHeight
                width = height * aspect
            }
        }

        return CGRect(
            x: horizontalDirection > 0 ? anchor.x : anchor.x - width,
            y: verticalDirection > 0 ? anchor.y : anchor.y - height,
            width: width,
            height: height
        ).integral
    }

    private func resizeHandle(near point: CGPoint, rect: CGRect) -> ResizeHandle? {
        let radius: CGFloat = 16 * interfaceScale
        return ResizeHandle.allCases.first(where: { handle in
            let location = handle.point(in: rect)
            return hypot(point.x - location.x, point.y - location.y) <= radius
        })
    }

    private func resizedRect(
        _ original: CGRect,
        handle: ResizeHandle,
        to point: CGPoint
    ) -> CGRect {
        if handle.isCorner {
            let anchor: CGPoint
            switch handle {
            case .bottomLeft: anchor = CGPoint(x: original.maxX, y: original.maxY)
            case .bottomRight: anchor = CGPoint(x: original.minX, y: original.maxY)
            case .topLeft: anchor = CGPoint(x: original.maxX, y: original.minY)
            case .topRight: anchor = CGPoint(x: original.minX, y: original.minY)
            default: return original
            }
            // 角手柄的比例约束跟随当前预设：预设模式保持比例（拖角等比），
            // “自由”模式自由缩放（不受原选区比例限制）。
            return selectionRect(
                from: anchor,
                to: point,
                constrainedAspect: selectedPreset.ratio
            )
        }

        var result = original
        switch handle {
        case .left:
            let newMinX = min(max(point.x, bounds.minX), original.maxX - 24)
            result.origin.x = newMinX
            result.size.width = original.maxX - newMinX
        case .right:
            result.size.width = min(max(point.x - original.minX, 24), bounds.maxX - original.minX)
        case .bottom:
            let newMinY = min(max(point.y, bounds.minY), original.maxY - 24)
            result.origin.y = newMinY
            result.size.height = original.maxY - newMinY
        case .top:
            result.size.height = min(max(point.y - original.minY, 24), bounds.maxY - original.minY)
        default:
            break
        }
        return result.integral
    }

    private func updatePresetButtons() {
        presetButtons.forEach { button in
            button.setSelected(button.tag == selectedPreset.rawValue)
        }
    }

    private func updateDimensionLink() {
        dimensionLinkButton.setLinked(dimensionLinkEnabled)
        dimensionLinkButton.toolTip = appLocalized(dimensionLinkEnabled ? "宽高比例已锁定" : "宽高比例未锁定")
    }

    private func updateSelectionUI(updateFields: Bool = true) {
        if updateFields {
            if let selectionRect {
                let scale = max(window?.backingScaleFactor ?? 1, 1)
                widthField.stringValue = String(Int((selectionRect.width * scale).rounded()))
                heightField.stringValue = String(Int((selectionRect.height * scale).rounded()))
            } else {
                widthField.stringValue = ""
                heightField.stringValue = ""
            }
        }

        confirmButton.isEnabled = selectionRect.map {
            $0.width >= 24 && $0.height >= 24
        } ?? false
        confirmButton.alphaValue = confirmButton.isEnabled ? 1 : 0.46
        // Visibility is derived in one place. A new drag keeps the controls
        // hidden; moving/resizing a settled region updates their anchor now.
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if recordingHighlight {
            drawRecordingHighlight(in: context)
            return
        }
        context.setFillColor(NSColor.black.withAlphaComponent(0.36).cgColor)
        context.fill(bounds)

        guard let selectionRect = visibleSelectionRect else { return }
        context.clear(selectionRect)

        let scale = interfaceScale
        // Keep the capture coordinates exact. Guides are inset only for
        // visibility, including when a side lies flush with a display edge.
        context.saveGState()
        let hairline = selectionRect.insetBy(dx: 0.5 * scale, dy: 0.5 * scale)
        context.setLineWidth(scale)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.34).cgColor)
        context.addPath(FramingGuides.thirds(in: hairline))
        context.strokePath()
        context.setShadow(offset: .zero, blur: 2, color: NSColor.black.withAlphaComponent(0.46).cgColor)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        context.stroke(hairline)
        context.setLineCap(.round)
        context.setLineWidth(3 * scale)
        context.setStrokeColor(NSColor.white.cgColor)
        context.addPath(FramingGuides.handles(in: selectionRect.insetBy(dx: 1.5 * scale, dy: 1.5 * scale), scale: scale))
        context.strokePath()
        context.restoreGState()

        // The toolbar shows the final pixel count. Only show the live
        // readout while the pointer is down, well away from the centre.
        guard dragOperation != nil else { return }
        let backingScale = max(window?.backingScaleFactor ?? 1, 1)
        let targetRect = self.selectionRect ?? selectionRect
        let sizeText = "\(Int((targetRect.width * backingScale).rounded())) × "
            + "\(Int((targetRect.height * backingScale).rounded()))"
        let string = NSAttributedString(
            string: sizeText,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5 * scale, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        )
        let textSize = string.size()
        let safe = controlsAvailableBounds.insetBy(dx: 8, dy: 8)
        let width = textSize.width + 24 * scale
        let height = 26 * scale
        let above = selectionRect.maxY + 8 * scale
        let y = above + height <= safe.maxY ? above : selectionRect.maxY - height - 10 * scale
        let badge = CGRect(x: min(max(selectionRect.midX - width / 2, safe.minX), safe.maxX - width),
                           y: min(max(safe.minY, y), safe.maxY - height), width: width, height: height)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 9 * scale, yRadius: 9 * scale).fill()
        string.draw(at: CGPoint(
            x: badge.midX - textSize.width / 2,
            y: badge.midY - textSize.height / 2
        ))
    }

    private func drawRecordingHighlight(in context: CGContext) {
        context.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
        context.fill(bounds)
        guard let selectionRect else { return }
        context.clear(selectionRect)
        let borderRect = selectionRect.insetBy(dx: 1.5, dy: 1.5)
        context.setStrokeColor(captureSelectionAccentNSColor.withAlphaComponent(0.96).cgColor)
        context.setLineWidth(3)
        context.stroke(borderRect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.82).cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [7, 7])
        context.stroke(borderRect)
    }

    // Compact only the toolbar; region geometry and drag handles retain their
    // existing screen scale, independent of the toolbar's visual size.
    private var controlCardScale: CGFloat {
        CaptureAreaSelectionLayout.scale(
            in: controlsAvailableBounds, preferred: min(0.85, interfaceScale)
        )
    }

    private var controlsAvailableBounds: CGRect {
        guard let window, let screen = window.screen else { return bounds }
        // NSScreen is global bottom-left geometry; convert through the actual
        // window so secondary/negative-origin screens share the same rule.
        let local = convert(window.convertFromScreen(screen.visibleFrame), from: nil)
            .intersection(bounds)
        return local.isEmpty || local.isNull ? bounds : local
    }

    private var interfaceScale: CGFloat {
        min(1, max(0.1, min((bounds.width - 24) / 830, (bounds.height - 24) / 76)))
    }
}
