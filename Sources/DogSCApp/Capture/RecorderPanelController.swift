import AppKit
import OSLog
import QuartzCore
import RecorderCore
import SwiftUI

enum RecorderPanelPolicy {
    static let styleMask: NSWindow.StyleMask = [.borderless]
    static let setupSize = NSSize(width: 358, height: 56)
    static let progressSize = NSSize(width: 224, height: 48)
    static let savedFrameKey = "recorder.panel.last-frame"

    static func contentSize(
        for phase: AppPhase) -> NSSize? {
        switch phase {
        case .setup:
            setupSize
        case .preparing, .finishing:
            progressSize
        case .recording:
            RecorderIslandLayout.full
        case .editor, .recordingComplete:
            nil
        }
    }

    static func measuredContentSize(_ size: NSSize) -> NSSize? {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    static func frame(
        centeredOn currentFrame: NSRect,
        contentSize: NSSize,
        visibleFrame: NSRect?
    ) -> NSRect {
        var frame = NSRect(
            x: currentFrame.minX + floor(currentFrame.width / 2) - floor(contentSize.width / 2),
            y: currentFrame.minY + floor(currentFrame.height / 2) - floor(contentSize.height / 2),
            width: contentSize.width,
            height: contentSize.height
        )
        frame.origin.x = frame.origin.x.rounded()
        frame.origin.y = frame.origin.y.rounded()
        guard let visibleFrame else { return frame }

        frame.origin.x = min(
            max(frame.origin.x, visibleFrame.minX),
            max(visibleFrame.maxX - frame.width, visibleFrame.minX)
        )
        frame.origin.y = min(
            max(frame.origin.y, visibleFrame.minY),
            max(visibleFrame.maxY - frame.height, visibleFrame.minY)
        )
        return frame
    }

    static func initialFrame(
        contentSize: NSSize,
        visibleFrame: NSRect
    ) -> NSRect {
        frame(centeredOn: visibleFrame, contentSize: contentSize,
              visibleFrame: visibleFrame)
    }
}

@MainActor
final class RecorderPanelController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let activateApplication: @MainActor () -> Void
    private var panel: RecorderPanel
    private let hostingView: RecorderHostingView<RecorderMainWindowRoot>
    private var hasPositionedPanel = false
    private var currentPhase: AppPhase
    private var measuredSize: CGSize?
    private let motion = RecorderPanelMotion()
    private var contentPresentationRevision: UInt64 = 0
    private var selectionIsActive = false
    private var selectionSource: RecorderSourceMode?
    private var framePersistTask: Task<Void, Never>?
    private let transition = RecorderPanelTransition()
    private let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "recorder-panel"
    )

    init(model: AppModel, activateApplication: @escaping @MainActor () -> Void = {
        NSApp.activate()
    }) {
        self.model = model
        self.activateApplication = activateApplication
        currentPhase = model.phase
        let initialSize = RecorderPanelPolicy.contentSize(
            for: model.phase)
            ?? RecorderPanelPolicy.setupSize
        hostingView = RecorderHostingView(
            rootView: RecorderMainWindowRoot(model: model, phase: model.phase)
        )
        hostingView.sizingOptions = []
        panel = RecorderPanel(frame: NSRect(origin: .zero, size: initialSize), activates: model.phase == .setup)
        super.init()
        contentPresentationRevision &+= 1
        hostingView.rootView = makeRoot(for: model.phase)
        configurePanel()
    }

    var window: NSPanel { panel }

    private var hidesSetupForSelection: Bool {
        currentPhase == .setup && selectionIsActive && selectionSource != .device
    }

    private func focusSetupForInteraction() {
        guard currentPhase == .setup, model.phase == .setup, !selectionIsActive,
              !model.captureSetup.isPresentingSelection, !model.cameraStudioIsPresented,
              !model.showsRequiredPermissionGate, !AppDialogPresenter.isPresenting,
              panel.isVisible, !panel.ignoresMouseEvents, panel.attachedSheet == nil,
              NSApp.modalWindow == nil else { return }
        if !NSRunningApplication.current.ownsMenuBar { activateApplication() }
        if !panel.isKeyWindow { panel.makeKey() }
    }

    private func transportKey(_ keyCode: UInt16) -> Bool {
        guard !selectionIsActive, model.phase == currentPhase, !model.cameraStudioIsPresented,
              model.errorMessage == nil, !AppDialogPresenter.isPresenting,
              RecorderPopoverPresenter.shared.identifier == nil else { return false }
        if currentPhase == .setup, keyCode == 53 {
            return WindowCoordinator.hideRecorderBesideEditor()
        }
        switch RecorderTransportKey(phase: currentPhase, stage: model.recorderTransitionStage, keyCode: keyCode) {
        case .begin:
            let savedMode = UserDefaults.standard.string(forKey: RecorderSourceMode.preferenceKey) ?? ""
            model.confirmRecorderChoice(.recorderChoice(savedMode))
        case .skip: model.skipRecordingCountdown()
        case .cancel: model.cancelRecordingCountdown()
        case .pause: model.toggleRecordingPause()
        case .stop: model.stopRecording()
        case nil: return false
        }
        return true
    }

    private func makeRoot(for phase: AppPhase) -> RecorderMainWindowRoot {
        let revision = contentPresentationRevision
        return RecorderMainWindowRoot(model: model, phase: phase) { [weak self] size in
            guard let self, revision == self.contentPresentationRevision, phase == self.currentPhase else { return }
            self.resizeContent(to: size)
        }
    }

    private func resizeContent(to reportedSize: CGSize) {
        guard let size = RecorderPanelPolicy.measuredContentSize(reportedSize),
              measuredSize != size else { return }
        let old = measuredSize
        measuredSize = size
        guard hasPositionedPanel else { return }
        var frame = motion.target ?? panel.frame
        if let old {
            frame.origin.x += RecorderIslandLayout.clockOffset(size) - RecorderIslandLayout.clockOffset(old)
        }
        let destination = RecorderPanelPolicy.frame(centeredOn: frame, contentSize: size,
            visibleFrame: panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame)
        motion.resize(panel, to: destination, animated: panel.isVisible && panel.alphaValue > 0)
    }

    func present(phase: AppPhase) {
        let phaseChanged = currentPhase != phase
        if phaseChanged {
            contentPresentationRevision &+= 1
        }
        let returnsFromCompletion = currentPhase == .recordingComplete && phase == .setup
        let shouldActivateSetup = (phaseChanged || !panel.isVisible) && !returnsFromCompletion
        if phaseChanged { RecorderPopoverPresenter.shared.dismiss() }
        currentPhase = phase
        DispatchQueue.main.async {
            (NSApplication.shared.delegate as? DogSCApplicationDelegate)?
                .refreshMainMenuBindings()
        }
        guard let fallbackSize = RecorderPanelPolicy.contentSize(for: phase) else {
            hide()
            return
        }
        if !hidesSetupForSelection {
            useActivatingPanel(phase == .setup && !selectionIsActive)
        }
        let contentSize = phaseChanged ? fallbackSize : measuredSize ?? fallbackSize

        panel.level = CaptureWindowLevelPolicy.level(for: .recorderPanel(
            phase: phase,
            selectionActive: selectionIsActive
        ))
        panel.sharingType = .readOnly
        if !hasPositionedPanel {
            panel.setContentSize(contentSize)
            let savedFrame = UserDefaults.standard.string(
                forKey: RecorderPanelPolicy.savedFrameKey
            ).map(NSRectFromString)
            let pointer = NSEvent.mouseLocation
            let pointerScreen = NSScreen.screens.first { $0.frame.contains(pointer) }
                ?? NSScreen.main
            let savedScreen = savedFrame.flatMap { saved in
                NSScreen.screens.first { !$0.frame.intersection(saved).isEmpty }
            }
            let destinationScreen = savedScreen ?? pointerScreen
            if let savedFrame, let destinationScreen {
                panel.setFrame(
                    RecorderPanelPolicy.frame(
                        centeredOn: savedFrame,
                        contentSize: contentSize,
                        visibleFrame: destinationScreen.visibleFrame
                    ),
                    display: false
                )
            } else if let destinationScreen {
                panel.setFrame(
                    RecorderPanelPolicy.initialFrame(
                        contentSize: contentSize,
                        visibleFrame: destinationScreen.visibleFrame
                    ),
                    display: false
                )
            } else {
                panel.center()
            }
            hasPositionedPanel = true
        }

        if phaseChanged {
            hostingView.rootView = makeRoot(for: phase)
            if !panel.isVisible { resizeContent(to: fallbackSize) }
            panel.contentView?.layoutSubtreeIfNeeded()
        }

        logger.info(
            "phase=\(String(describing: phase), privacy: .public) frame=\(self.panel.frame.width, privacy: .public)x\(self.panel.frame.height, privacy: .public)"
        )
        guard !hidesSetupForSelection else {
            transition.hide(panel, animated: true)
            return
        }
        if phaseChanged || !panel.isVisible || panel.alphaValue < 1 {
            transition.show(panel, animated: true)
        }
        if phase == .setup, !selectionIsActive, shouldActivateSetup {
            activateApplication()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func setCaptureSelectionActive(
        _ active: Bool,
        source: RecorderSourceMode? = nil,
        restoringSetup: Bool = true
    ) {
        if selectionIsActive != active {
            if active { FirstUseTourController.controller(for: .recorder).suspend() }
            else { FirstUseTourController.controller(for: .recorder).resume() }
        }
        selectionIsActive = active
        selectionSource = active ? source : nil
        panel.level = CaptureWindowLevelPolicy.level(for: .recorderPanel(
            phase: currentPhase,
            selectionActive: active
        ))
        if hidesSetupForSelection {
            RecorderPopoverPresenter.shared.dismiss()
            panel.makeFirstResponder(nil)
            transition.hide(panel, animated: true)
        } else if !active, restoringSetup, currentPhase == .setup {
            present(phase: .setup)
        } else if active, currentPhase == .setup {
            present(phase: .setup)
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        motion.settle()
        FirstUseTourController.controller(for: .recorder).suspend()
        transition.hide(panel, animated: false)
    }

    func bringToFront() {
        guard currentPhase != .editor, !hidesSetupForSelection else { return }
        transition.show(panel, animated: !panel.isVisible)
        activateApplication()
        panel.makeKeyAndOrderFront(nil)
    }

    func shutdown() {
        motion.cancel()
        framePersistTask?.cancel()
        RecorderPopoverPresenter.shared.dismiss()
        transition.hide(panel, animated: false)
        panel.contentView = nil
        panel.close()
    }

    private func useActivatingPanel(_ activates: Bool) {
        guard panel.activatesOnClick != activates else { return }
        motion.settle()
        let frame = panel.frame
        let visible = panel.isVisible && !panel.ignoresMouseEvents
        let wasKey = panel.isKeyWindow
        transition.hide(panel, animated: false)
        panel.delegate = nil
        panel.identifier = nil
        panel.contentView = nil
        panel.close()
        panel = RecorderPanel(frame: frame, activates: activates)
        configurePanel()
        if visible {
            transition.show(panel, animated: false)
            if wasKey && NSApp.isActive { panel.makeKey() }
        }
    }

    private func configurePanel() {
        panel.onUserInteraction = { [weak self] in self?.focusSetupForInteraction() }
        panel.onTransportKey = { [weak self] keyCode in
            self?.transportKey(keyCode) ?? false
        }
        panel.identifier = recorderMainWindowIdentifier
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        panel.appearance = nil
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.displaysWhenScreenProfileChanges = true
        if #available(macOS 15.0, *) {
            panel.isMovableByWindowBackground = false
        } else {
            panel.isMovableByWindowBackground = true
        }
        panel.acceptsMouseMovedEvents = true
        panel.tabbingMode = .disallowed
        panel.level = CaptureWindowLevelPolicy.level(for: .recorderPanel(
            phase: currentPhase,
            selectionActive: selectionIsActive
        ))
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
        ]
        panel.delegate = self
    }

    func windowWillMove(_ notification: Notification) {
        if NSEvent.pressedMouseButtons & 1 != 0 { focusSetupForInteraction() }
        motion.settle()
    }

    func windowDidMove(_ notification: Notification) {
        guard hasPositionedPanel, notification.object as? NSWindow === panel else { return }
        guard motion.target == nil else { return }
        var savedFrame = panel.frame
        savedFrame.origin.x -= RecorderIslandLayout.clockOffset(savedFrame.size)
        framePersistTask?.cancel()
        framePersistTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(
                NSStringFromRect(savedFrame),
                forKey: RecorderPanelPolicy.savedFrameKey
            )
        }
    }
}

enum RecorderTransportKey {
    case begin, skip, cancel, pause, stop

    init?(phase: AppPhase, stage: RecorderTransitionStage, keyCode: UInt16) {
        switch (phase, keyCode) {
        case (.setup, 36), (.setup, 76), (.setup, 49): self = .begin
        case (.preparing, 36), (.preparing, 76), (.preparing, 53):
            guard case .countdown = stage else { return nil }
            self = keyCode == 53 ? .cancel : .skip
        case (.recording, 49): self = .pause
        case (.recording, 36), (.recording, 76): self = .stop
        default: return nil
        }
    }
}

final class RecorderPanel: NSPanel {
    convenience init(frame: NSRect, activates: Bool) {
        let mask = RecorderPanelPolicy.styleMask
        self.init(contentRect: frame, styleMask: activates ? mask : mask.union(.nonactivatingPanel),
                  backing: .buffered, defer: false)
    }

    var onUserInteraction: (() -> Void)?
    var onTransportKey: ((UInt16) -> Bool)?
    weak var editorShortcut: RecorderEditorShortcut.Anchor?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.window === self { onUserInteraction?() }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        guard event.window === self, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              [36, 49, 53, 76].contains(event.keyCode),
              !event.targetsPresentedContent, !(firstResponder is NSText), !(firstResponder is NSTextField)
        else { return super.keyDown(with: event) }
        guard !event.isARepeat else { return }
        if onTransportKey?(event.keyCode) != true { super.keyDown(with: event) }
    }

    override var canBecomeKey: Bool { true }
    var activatesOnClick: Bool { !styleMask.contains(.nonactivatingPanel) }
    override var canBecomeMain: Bool { activatesOnClick }
}
