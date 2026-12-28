import AppKit
import CoreText
import ScreenCaptureKit
import SwiftUI

struct CaptureWindowInfo: Identifiable, Equatable, Sendable {
    let id: UInt32
    let title: String
    let applicationName: String
    let applicationBundleIdentifier: String?
    let applicationProcessID: pid_t
    let frame: CGRect

    var pickerLabel: String {
        title.isEmpty ? applicationName : "\(applicationName) · \(title)"
    }

    @MainActor
    static func available() async throws -> [CaptureWindowInfo] {
        let content = try await ScreenCaptureAccess.content(
            excludingDesktopWindows: true,
            // Full-screen windows live in separate Spaces. Keep their exact
            // identities in the catalog; CGWindowList still restricts hover
            // and clicks to the frontmost visible window under the pointer.
            onScreenWindowsOnly: false
        )
        let ignoredSystemApplications: Set<String> = [
            "com.apple.dock",
            "com.apple.WindowManager",
            "com.apple.controlcenter",
            "com.apple.notificationcenterui",
        ]
        return content.windows
            .filter { window in
                guard let owner = window.owningApplication, window.windowID != 0,
                      window.frame.width >= 160,
                      window.frame.height >= 100,
                      !ignoredSystemApplications.contains(owner.bundleIdentifier)
                else { return false }
                return CaptureWindowSelectionPolicy.permitsCapture(
                    id: window.windowID, ownerPID: owner.processID, bundleIdentifier: owner.bundleIdentifier
                )
            }
            .map { window in
                CaptureWindowInfo(
                    id: window.windowID,
                    title: window.title ?? "",
                    applicationName: window.owningApplication?.applicationName ?? appLocalized("应用窗口"),
                    applicationBundleIdentifier: window.owningApplication?.bundleIdentifier,
                    applicationProcessID: window.owningApplication?.processID ?? 0,
                    frame: window.frame
                )
            }
            .sorted { left, right in
                left.pickerLabel.localizedStandardCompare(right.pickerLabel) == .orderedAscending
            }
    }
}

let windowSelectionOverlayIdentifier = NSUserInterfaceItemIdentifier(
    "cn.laogou.dogsc.window-selection-overlay"
)

@MainActor
final class CaptureWindowSelector {
    private struct PendingSelectionClick {
        let token: CaptureSelectionToken
        let generation: UInt64
        let screenPoint: CGPoint
        let windowID: UInt32
    }

    var onSelect: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)?
    var onUnlock: ((CaptureSelectionToken) -> Void)?
    var onStart: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)?
    var onCancel: ((CaptureSelectionToken, ScreenCaptureAccessIssue?) -> Void)?

    private var overlayPanels: [WindowSelectionPanel] = []
    private var pollingTask: Task<Void, Never>?
    private var localKeyMonitor: Any?
    private var windows: [CaptureWindowInfo] = []
    private var surfaces: [CaptureWindowSurface] = []
    private var intent: CaptureSelectionIntent = .record
    private let stackLookup: @MainActor () -> [CaptureWindowSurface]
    private let catalogLookup: @MainActor () async throws -> [CaptureWindowInfo]
    // Hover is presentation only; selectedWindowID owns the confirmed identity.
    private var hoveredWindow: CaptureWindowInfo?
    private var selectedWindowID: UInt32?
    private var pendingSelectionClick: PendingSelectionClick?
    private var selectionClickGeneration: UInt64 = 0
    private var refreshCounter = 0
    private var isRecordingHighlight = false
    private var activeToken: CaptureSelectionToken?
    private var trackedGeometry: CaptureWindowGeometry?
    private let transition = CaptureSelectionTransition()
    private let geometryLookup: @MainActor (UInt32) -> CaptureWindowGeometry?
    private let recordingWindowLookup: @MainActor (UInt32, CaptureWindowGeometry) -> CaptureWindowInfo?

    init(
        geometryLookup: @escaping @MainActor (UInt32) -> CaptureWindowGeometry?
            = CaptureWindowGeometryLookup.live(windowID:),
        recordingWindowLookup: @escaping @MainActor (UInt32, CaptureWindowGeometry) -> CaptureWindowInfo?
            = CaptureWindowSelector.recordingGuideWindow(windowID:geometry:),
        stackLookup: @escaping @MainActor () -> [CaptureWindowSurface] = CaptureWindowSurface.onScreen,
        catalogLookup: @escaping @MainActor () async throws -> [CaptureWindowInfo] = CaptureWindowInfo.available
    ) {
        self.stackLookup = stackLookup
        self.catalogLookup = catalogLookup
        self.geometryLookup = geometryLookup
        self.recordingWindowLookup = recordingWindowLookup
    }

    func start(token: CaptureSelectionToken, intent: CaptureSelectionIntent = .record) {
        stop()
        self.intent = intent
        activeToken = token
        isRecordingHighlight = false
        selectedWindowID = nil
        trackedGeometry = nil
        createOverlayPanels(token: token)
        installSelectionKeyMonitor(token: token)
        makePointerScreenOverlayKey()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshAndTrackSelection(token: token)
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    func stop(preservingRetiringPanels: Bool = false) {
        closeSelection(animated: false)
        if !preservingRetiringPanels { transition.finishImmediately() }
    }

    private func closeSelection(animated: Bool) {
        activeToken = nil
        invalidatePendingSelectionClick()
        pollingTask?.cancel()
        pollingTask = nil
        removeSelectionKeyMonitor()
        let retiringPanels = overlayPanels
        overlayPanels = []
        windows = []
        surfaces = []
        hoveredWindow = nil
        selectedWindowID = nil
        refreshCounter = 0
        isRecordingHighlight = false
        trackedGeometry = nil
        retiringPanels.forEach { $0.prepareForRetirement() }
        transition.retire(retiringPanels, animated: animated)
    }

    func lockSelectionForRecording(windowID: UInt32) {
        invalidatePendingSelectionClick()
        let geometry = validGeometry(for: windowID)
            ?? trackedGeometry.flatMap { $0.windowID == windowID ? $0 : nil }
        guard let geometry,
              let selected = windows.first(where: { $0.id == windowID })
                ?? hoveredWindow.flatMap({ $0.id == windowID ? $0 : nil })
                ?? recordingWindowLookup(windowID, geometry) else {
            stop()
            return
        }
        let createsGuidePanels = overlayPanels.isEmpty
        if createsGuidePanels {
            // A new take has no selector session. Rebuild only the guide for
            // the original window ID, without selection callbacks or focus.
            overlayPanels = NSScreen.screens.map { WindowSelectionPanel(screen: $0) }
            windows = [selected]
        }
        hoveredWindow = selected
        selectedWindowID = windowID
        activeToken = nil
        pollingTask?.cancel()
        pollingTask = nil
        removeSelectionKeyMonitor()
        isRecordingHighlight = true
        if !createsGuidePanels { transition.settlePresentation(overlayPanels) }
        overlayPanels.forEach {
            $0.ignoresMouseEvents = true
            $0.makeFirstResponder(nil)
            $0.resignKey()
            $0.resignMain()
        }
        trackedGeometry = geometry
        updateOverlays(
            for: selected,
            targetFrameOverride: geometry.frame,
            animatePresentation: createsGuidePanels
        )
    }

    func updateRecordingGeometry(_ geometry: CaptureWindowGeometry?) {
        guard isRecordingHighlight, let selectedWindowID else { return }
        // A missing WindowServer result is not the end of a recording. Keep
        // the last guide until a visible position for the same window arrives.
        guard let geometry, geometry.windowID == selectedWindowID,
              overlayPanels.contains(where: {
                  CaptureOverlayScreenPolicy.localCutout(
                      targetFrame: geometry.frame, screenFrame: $0.frame
                  ) != nil
              }),
              let selected = selectedWindow ?? hoveredWindow.flatMap({
                  $0.id == selectedWindowID ? $0 : nil
              }) else { return }
        trackedGeometry = geometry
        hoveredWindow = selected
        updateOverlays(for: selected, targetFrameOverride: geometry.frame)
    }

    private var selectedWindow: CaptureWindowInfo? {
        guard let selectedWindowID else { return nil }
        return windows.first(where: { $0.id == selectedWindowID })
    }

    private func createOverlayPanels(token: CaptureSelectionToken) {
        overlayPanels.forEach { $0.orderOut(nil) }
        overlayPanels = NSScreen.screens.map { screen in
            let panel = WindowSelectionPanel(screen: screen, intent: intent)
            panel.onStart = { [weak self] in
                self?.startSelectedWindow(token: token)
            }
            panel.onCancel = { [weak self] in
                self?.cancelSelection(token: token)
            }
            panel.onCanvasClick = { [weak self] point in
                self?.handleSelectionClick(at: point, token: token)
            }
            transition.present(panel)
            return panel
        }
        updateOverlays(for: nil)
    }

    private func makePointerScreenOverlayKey() {
        guard let index = CaptureOverlayScreenPolicy.keyScreenIndex(
            pointer: NSEvent.mouseLocation,
            screenFrames: overlayPanels.map(\.frame)
        ) else { return }
        let keyPanel = overlayPanels[index]
        keyPanel.makeKeyAndOrderFront(nil)
        keyPanel.makeKey()
    }

    private func installSelectionKeyMonitor(token: CaptureSelectionToken) {
        removeSelectionKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved]) {
            [weak self] event in
            guard let self, activeToken == token else { return event }
            if event.type == .mouseMoved {
                // Match the pointer at event cadence using the cached stack.
                // Clicks re-read the live stack before committing an identity.
                refreshHoverHighlight(token: token)
                return event
            }
            return handleKey(event, token: token) ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent, token: CaptureSelectionToken) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 || (modifiers == [.command] && event.keyCode == 13) {
            cancelSelection(token: token)
            return true
        }
        if modifiers == [.command], event.charactersIgnoringModifiers?.lowercased() == "r" {
            if !event.isARepeat { startSelectedWindow(token: token) }
            return true
        }
        guard modifiers.subtracting(.shift).isEmpty else { return false }
        switch event.keyCode {
        case 36, 49, 76:
            // Keyboard confirmation requires an explicit choice; a hover is
            // never enough to start recording a real user's window.
            if !event.isARepeat { startSelectedWindow(token: token) }
            return true
        case 48, 123...126, 18...21, 22, 23, 25, 26, 28:
            surfaces = stackLookup()
            let ids = CaptureWindowSurface.navigable(surfaces, catalog: windows,
                                                     screens: overlayPanels.map(\.frame))
            guard !ids.isEmpty else { return true }
            let index: Int
            if let key = event.charactersIgnoringModifiers, let number = Int(key), (1...9).contains(number) {
                index = number - 1
            } else {
                let previous = event.keyCode == 123 || event.keyCode == 126
                    || (event.keyCode == 48 && modifiers.contains(.shift))
                let current = selectedWindowID.flatMap { ids.firstIndex(of: $0) }
                index = ((current ?? (previous ? 0 : -1)) + (previous ? -1 : 1) + ids.count) % ids.count
            }
            guard ids.indices.contains(index), let chosen = windows.first(where: { $0.id == ids[index] }),
                  let geometry = validGeometry(for: chosen.id) else { return true }
            invalidatePendingSelectionClick()
            lock(chosen, geometry: geometry, token: token)
            return true
        default: return false
        }
    }

    private func removeSelectionKeyMonitor() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func cancelSelection(token: CaptureSelectionToken, issue: ScreenCaptureAccessIssue? = nil) {
        guard activeToken == token else { return }
        closeSelection(animated: true)
        onCancel?(token, issue)
    }

    private func refreshAndTrackSelection(token: CaptureSelectionToken) async {
        guard activeToken == token else { return }
        if let pendingSelectionClick,
           !isClickTargetStillValid(pendingSelectionClick) {
            invalidatePendingSelectionClick()
        }
        if windows.isEmpty || refreshCounter % 8 == 0 || pendingSelectionClick != nil {
            let pendingClickAtRefresh = pendingSelectionClick
            let refreshedWindows: [CaptureWindowInfo]?
            do {
                refreshedWindows = try await catalogLookup()
            } catch let issue as ScreenCaptureAccessIssue {
                guard !Task.isCancelled else { return }
                // Stop polling on a terminal access failure, even when the
                // selector already displayed a successful first catalog.
                cancelSelection(token: token, issue: issue)
                return
            } catch {
                refreshedWindows = nil
            }
            guard activeToken == token, !Task.isCancelled else { return }
            // A successful empty catalog means the window disappeared. A
            // transient ScreenCaptureKit error must not impersonate that state.
            if let refreshedWindows {
                windows = refreshedWindows
                if let pendingClickAtRefresh {
                    completeSelectionClick(pendingClickAtRefresh)
                } else if let pendingSelectionClick,
                          windows.contains(where: { $0.id == pendingSelectionClick.windowID }) {
                    // A click made during the initial catalog fetch may use its
                    // exact identity as soon as that identity becomes available.
                    completeSelectionClick(pendingSelectionClick)
                }
            }
        }
        guard activeToken == token, !Task.isCancelled else { return }
        refreshCounter += 1

        if let selectedWindowID {
            let geometry = validGeometry(for: selectedWindowID)
            guard let selectedWindow = CaptureWindowSelectionPolicy.lockedWindow(
                id: selectedWindowID,
                catalog: windows,
                geometry: geometry
            ) else {
                unlockMissingSelection(token: token)
                return
            }
            guard hoveredWindow != selectedWindow || trackedGeometry != geometry else { return }
            hoveredWindow = selectedWindow
            trackedGeometry = geometry
            updateOverlays(for: selectedWindow, targetFrameOverride: geometry?.frame)
            return
        }
        surfaces = stackLookup()
        refreshHoverHighlight(token: token)
    }

    private func refreshHoverHighlight(token: CaptureSelectionToken, forceUpdate: Bool = false) {
        guard activeToken == token, !isRecordingHighlight, selectedWindowID == nil else { return }
        let pointer = NSEvent.mouseLocation
        let candidate: CaptureWindowInfo?
        let geometry: CaptureWindowGeometry?
        if let surface = surfaces.first(where: { $0.frame.contains(pointer) }),
           let window = windows.first(where: { $0.id == surface.id }) {
            candidate = window
            geometry = CaptureWindowGeometry(windowID: window.id, frame: surface.frame)
        } else {
            candidate = nil
            geometry = nil
        }
        guard forceUpdate || hoveredWindow != candidate || trackedGeometry != geometry else { return }
        hoveredWindow = candidate
        trackedGeometry = geometry
        updateOverlays(for: candidate, targetFrameOverride: geometry?.frame)
    }

    private func frontmostWindowID(at point: CGPoint) -> UInt32? {
        stackLookup().first(where: { $0.frame.contains(point) })?.id
    }

    private func startSelectedWindow(token: CaptureSelectionToken) {
        guard activeToken == token, let selectedWindow else { return }
        guard validGeometry(for: selectedWindow.id) != nil else {
            unlockMissingSelection(token: token)
            return
        }
        if intent == .record {
            lockSelectionForRecording(windowID: selectedWindow.id)
        } else {
            closeSelection(animated: true)
        }
        onStart?(selectedWindow, token)
    }

    private func handleSelectionClick(
        at screenPoint: CGPoint,
        token: CaptureSelectionToken
    ) {
        guard activeToken == token else { return }
        guard !isRecordingHighlight else { return }
        invalidatePendingSelectionClick()

        let id = frontmostWindowID(at: screenPoint)
        if let selectedWindowID {
            if selectedWindowID == id, validGeometry(for: selectedWindowID)?.frame.contains(screenPoint) == true {
                startSelectedWindow(token: token)
                return
            }
            // A single click switches even if the two windows overlap.
            unlockMissingSelection(token: token)
            guard activeToken == token else { return }
        }
        guard let windowID = id else { return }
        let click = PendingSelectionClick(
            token: token,
            generation: selectionClickGeneration,
            screenPoint: screenPoint,
            windowID: windowID
        )
        pendingSelectionClick = click
        if windows.contains(where: { $0.id == windowID }) {
            completeSelectionClick(click)
        }
    }

    private func completeSelectionClick(_ click: PendingSelectionClick) {
        guard activeToken == click.token, !isRecordingHighlight,
              selectedWindowID == nil,
              pendingSelectionClick?.generation == click.generation,
              selectionClickGeneration == click.generation else { return }
        pendingSelectionClick = nil
        guard let window = windows.first(where: { $0.id == click.windowID }),
              let geometry = validGeometry(for: click.windowID),
              geometry.frame.contains(click.screenPoint),
              frontmostWindowID(at: click.screenPoint) == click.windowID else { return }
        lock(window, geometry: geometry, token: click.token)
    }

    private func lock(_ window: CaptureWindowInfo, geometry: CaptureWindowGeometry,
                      token: CaptureSelectionToken) {
        let generation = selectionClickGeneration
        hoveredWindow = window
        selectedWindowID = window.id
        trackedGeometry = geometry
        onSelect?(window, token)
        guard activeToken == token, selectionClickGeneration == generation,
              selectedWindowID == window.id else { return }
        updateOverlays(for: window, targetFrameOverride: geometry.frame)
    }

    private func isClickTargetStillValid(_ click: PendingSelectionClick) -> Bool {
        activeToken == click.token && selectionClickGeneration == click.generation
            && validGeometry(for: click.windowID)?.frame.contains(click.screenPoint) == true
            && frontmostWindowID(at: click.screenPoint) == click.windowID
    }

    private func invalidatePendingSelectionClick() {
        selectionClickGeneration &+= 1
        pendingSelectionClick = nil
    }

    private func validGeometry(for windowID: UInt32) -> CaptureWindowGeometry? {
        guard let geometry = geometryLookup(windowID), geometry.windowID == windowID,
              geometry.frame.minX.isFinite, geometry.frame.minY.isFinite,
              geometry.frame.width.isFinite, geometry.frame.height.isFinite,
              geometry.frame.width > 0, geometry.frame.height > 0 else { return nil }
        return geometry
    }

    static func recordingGuideWindow(
        windowID: UInt32,
        geometry: CaptureWindowGeometry
    ) -> CaptureWindowInfo? {
        guard geometry.windowID == windowID,
              let descriptions = CGWindowListCopyWindowInfo(
                [.optionIncludingWindow, .excludeDesktopElements],
                CGWindowID(windowID)
              ) as? [[String: Any]],
              let description = descriptions.first(where: {
                ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
              }),
              (description[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let ownerPID = (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
        let application = NSRunningApplication(processIdentifier: ownerPID)
        guard CaptureWindowSelectionPolicy.permitsCapture(
            id: windowID, ownerPID: ownerPID, bundleIdentifier: application?.bundleIdentifier
        ) else { return nil }
        let frame = geometry.frame
        return CaptureWindowInfo(
            id: windowID,
            title: description[kCGWindowName as String] as? String ?? "",
            applicationName: application?.localizedName
                ?? description[kCGWindowOwnerName as String] as? String
                ?? appLocalized("应用窗口"),
            applicationBundleIdentifier: application?.bundleIdentifier,
            applicationProcessID: ownerPID,
            frame: CGRect(
                x: frame.minX,
                y: CGDisplayBounds(CGMainDisplayID()).height - frame.maxY,
                width: frame.width,
                height: frame.height
            )
        )
    }

    private func unlockMissingSelection(token: CaptureSelectionToken) {
        guard activeToken == token, selectedWindowID != nil else { return }
        invalidatePendingSelectionClick()
        selectedWindowID = nil
        hoveredWindow = nil
        trackedGeometry = nil
        onUnlock?(token)
        guard activeToken == token, selectedWindowID == nil else { return }
        surfaces = stackLookup()
        refreshHoverHighlight(token: token, forceUpdate: true)
    }

    private func updateOverlays(
        for window: CaptureWindowInfo?,
        targetFrameOverride: CGRect? = nil,
        animatePresentation: Bool = false
    ) {
        let targetFrame = targetFrameOverride ?? window.map { appKitFrame(for: $0.frame) }
        let targetPanel = targetFrame.flatMap { target in
            CaptureOverlayScreenPolicy.largestIntersectionIndex(
                targetFrame: target,
                screenFrames: overlayPanels.map(\.frame)
            ).map { overlayPanels[$0] }
        }

        for panel in overlayPanels {
            let localCutout = CaptureOverlayScreenPolicy.localCutout(
                targetFrame: targetFrame,
                screenFrame: panel.frame
            )
            let showsControls = !isRecordingHighlight
                && selectedWindowID == window?.id
                && selectedWindowID != nil
                && window != nil
                && panel === targetPanel
            panel.update(
                cutoutFrame: localCutout,
                window: window,
                showsControls: showsControls,
                selectionLocked: selectedWindowID != nil,
                recordingHighlight: isRecordingHighlight
            )
            if isRecordingHighlight && (panel !== targetPanel || localCutout == nil) {
                // Retain the panel for moves back to this display, but take
                // it out of every Space while another display owns the guide.
                transition.settlePresentation([panel])
                panel.orderOut(nil)
            } else if animatePresentation {
                // New takes reveal only guides with a visible target.
                transition.present(panel)
            } else {
                panel.orderFrontRegardless()
            }
        }
    }

    private func appKitFrame(for quartzFrame: CGRect) -> CGRect {
        let mainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: quartzFrame.minX,
            y: mainDisplayHeight - quartzFrame.maxY,
            width: quartzFrame.width,
            height: quartzFrame.height
        )
    }
}

private final class WindowSelectionPanel: NSPanel {
    var onStart: (() -> Void)? { didSet { selectionView.onStart = onStart } }
    var onCancel: (() -> Void)? { didSet { selectionView.onCancel = onCancel } }
    var onCanvasClick: ((CGPoint) -> Void)?

    private let selectionView = WindowSelectionOverlayView()
    private var retiring = false
    private var recordingGuide = false

    init(screen: NSScreen, intent: CaptureSelectionIntent = .record) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        setFrame(screen.frame, display: false)
        identifier = windowSelectionOverlayIdentifier
        appearance = nil
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = CaptureWindowLevelPolicy.level(for: .selectionOverlay)
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        sharingType = .readOnly
        selectionView.intent = intent
        acceptsMouseMovedEvents = true
        selectionView.frame = CGRect(origin: .zero, size: screen.frame.size)
        selectionView.autoresizingMask = [.width, .height]
        contentView = selectionView
        ignoresMouseEvents = false
        selectionView.onCanvasClick = { [weak self] localPoint in
            guard let self else { return }
            self.onCanvasClick?(CGPoint(
                x: self.frame.minX + localPoint.x,
                y: self.frame.minY + localPoint.y
            ))
        }
    }

    override var canBecomeKey: Bool { !retiring && !recordingGuide }
    override var canBecomeMain: Bool { false }

    func prepareForRetirement() {
        retiring = true
        onStart = nil
        onCancel = nil
        onCanvasClick = nil
        selectionView.prepareForRetirement()
    }

    func update(
        cutoutFrame: CGRect?,
        window: CaptureWindowInfo?,
        showsControls: Bool,
        selectionLocked: Bool,
        recordingHighlight: Bool
    ) {
        recordingGuide = recordingHighlight
        level = CaptureWindowLevelPolicy.level(
            for: recordingHighlight ? .recordingGuideOverlay : .selectionOverlay
        )
        let icon = showsControls ? window.flatMap {
            NSRunningApplication(processIdentifier: $0.applicationProcessID)?.icon
        } : nil
        selectionView.update(
            cutoutFrame: cutoutFrame,
            windowIdentity: window?.id,
            appName: window?.applicationName,
            windowTitle: window?.title,
            windowSize: window?.frame.size,
            appIcon: icon,
            showsControls: showsControls,
            selectionLocked: selectionLocked,
            recordingHighlight: recordingHighlight
        )
        ignoresMouseEvents = recordingHighlight
    }
}

final class WindowSelectionOverlayView: NSView {
    var intent: CaptureSelectionIntent = .record
    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCanvasClick: ((CGPoint) -> Void)?
    private let dimmingLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    private let rim = CAShapeLayer()
    private let card = CaptureSelectionCardView()
    private let hint = CaptureSelectionCardView()
    private let hintContent = EscapeHintContentView()
    private let hintTransition = CaptureSelectionCardTransition()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let cancelButton = CaptureSelectionNativeButton()
    private let startButton = CaptureSelectionNativeButton()
    private var cutoutFrame: CGRect?
    private var windowIdentity: UInt32?
    private var showsControls = false
    private var selectionLocked = false
    private var recordingHighlight = false
    private var acceptsSelectionInput = true
    private let cardTransition = CaptureSelectionCardTransition()
    private var languageBinding: AppLanguageBinding?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureSubviews()
    }
    required init?(coder: NSCoder) { super.init(coder: coder); configureSubviews() }

    private func configureSubviews() {
        wantsLayer = true
        dimmingLayer.fillRule = .evenOdd
        for stroke in [rim, outlineLayer] {
            stroke.fillColor = nil
            stroke.lineCap = .round
            stroke.lineJoin = .round
        }
        layer?.addSublayer(dimmingLayer)
        layer?.addSublayer(rim)
        layer?.addSublayer(outlineLayer)
        hintContent.kind = .window
        hint.useSelectionStyle(radius: 12)
        hint.addSubview(hintContent)
        hint.isHidden = true
        addSubview(hint)
        card.useSelectionStyle(radius: RecorderStyle.cardRadius)
        addSubview(card)
        card.isHidden = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 7
        iconView.layer?.masksToBounds = true
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = captureSelectionInkNSColor
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = captureSelectionInkNSColor.withAlphaComponent(0.56)
        detailLabel.lineBreakMode = .byTruncatingTail
        for view in [iconView, titleLabel, detailLabel, cancelButton, startButton] { card.addSubview(view) }
        for button in [cancelButton, startButton] {
            button.isBordered = false
            button.focusRingType = .none
            button.font = .systemFont(ofSize: 13, weight: .semibold)
            button.wantsLayer = true
            button.layer?.cornerRadius = RecorderStyle.controlRadius
            button.layer?.cornerCurve = .continuous
            button.target = self
        }
        cancelButton.title = appLocalized("取消")
        cancelButton.contentTintColor = captureSelectionInkNSColor
        cancelButton.layer?.backgroundColor = NSColor.clear.cgColor
        cancelButton.action = #selector(cancelSelection(_:))
        startButton.contentTintColor = SkyInk.inverse
        startButton.captureKeyboardFocusColor = SkyInk.title.withAlphaComponent(0.65)
        startButton.layer?.backgroundColor = captureSelectionPlatinumNSColor.cgColor
        startButton.action = #selector(startRecording(_:))
        languageBinding = AppLanguageBinding { [weak self] in self?.refreshLanguage() }
    }

    private func refreshLanguage() {
        cancelButton.title = appLocalized("取消")
        hintContent.refreshLanguage()
        needsLayout = true
        updateStartAppearance()
    }

    private func updateStartAppearance() {
        startButton.layer?.backgroundColor = (selectionLocked
            ? captureSelectionPlatinumNSColor : SkyInk.title.withAlphaComponent(0.1)).cgColor
        let label = appLocalized(intent == .frame ? "选用窗口" : "开始录制")
        let action = intent == .frame ? label : "●  " + label
        startButton.setAccessibilityLabel(selectionLocked ? label : appLocalized("单击窗口以锁定"))
        let startTitle = NSMutableAttributedString(string: selectionLocked
            ? action : appLocalized("单击窗口以锁定"), attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: selectionLocked ? SkyInk.inverse : captureSelectionInkNSColor.withAlphaComponent(0.56)])
        if selectionLocked {
            startTitle.append(NSAttributedString(string: "  ↩", attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: SkyInk.inverse.withAlphaComponent(0.76)]))
        }
        startButton.attributedTitle = startTitle
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hintContent.needsDisplay = true
            updateStartAppearance()
            needsLayout = true
            CATransaction.commit()
        }
    }

    func update(cutoutFrame: CGRect?, windowIdentity: UInt32?, appName: String?, windowTitle: String?,
                windowSize: CGSize?, appIcon: NSImage?, showsControls: Bool, selectionLocked: Bool, recordingHighlight: Bool) {
        let targetChanged = self.windowIdentity != windowIdentity
        let firstLock = selectionLocked && !self.selectionLocked
        let highlightChanged = recordingHighlight != self.recordingHighlight
        let previousDimmingColor = dimmingLayer.presentation()?.fillColor ?? dimmingLayer.fillColor
        self.cutoutFrame = cutoutFrame
        self.windowIdentity = windowIdentity
        self.showsControls = appName != nil && showsControls && !recordingHighlight
        self.selectionLocked = selectionLocked
        self.recordingHighlight = recordingHighlight
        if self.showsControls {
            titleLabel.stringValue = appName ?? ""
            // A window titled after its own app says nothing new; show its size.
            let size = windowSize.map { "\(Int($0.width)) × \(Int($0.height))" } ?? ""
            if let windowTitle, !windowTitle.isEmpty, windowTitle != appName { detailLabel.stringValue = windowTitle }
            else { detailLabel.stringValue = size }
        }
        cancelButton.isEnabled = self.showsControls
        startButton.isEnabled = selectionLocked && self.showsControls
        startButton.alphaValue = 1
        updateStartAppearance()
        if (targetChanged || firstLock), self.showsControls {
            iconView.image = appIcon ?? EditorSymbolImage.image(.window, description: appName)
        }
        needsLayout = true
        needsDisplay = true
        layoutSubtreeIfNeeded()
        if highlightChanged, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let tint = CABasicAnimation(keyPath: "fillColor")
            tint.fromValue = previousDimmingColor
            tint.toValue = dimmingLayer.fillColor
            tint.duration = 0.18
            tint.timingFunction = CAMediaTimingFunction(name: .easeOut)
            dimmingLayer.add(tint, forKey: "recording-highlight-tint")
        }
    }

    func prepareForRetirement() {
        acceptsSelectionInput = false
        hintTransition.stop()
        onStart = nil
        onCancel = nil
        onCanvasClick = nil
        cardTransition.stop()
        cancelButton.isEnabled = false
        startButton.isEnabled = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard acceptsSelectionInput, !recordingHighlight else { return nil }
        guard showsControls else { return self }
        let visibleFrame = cardTransition.visibleFrame(of: card)
        guard visibleFrame.contains(point) else { return self }
        return card.hitTest(CGPoint(
            x: point.x - visibleFrame.minX + card.frame.minX,
            y: point.y - visibleFrame.minY + card.frame.minY
        )) ?? self
    }

    override func mouseDown(with event: NSEvent) {
        guard acceptsSelectionInput, !recordingHighlight else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard !showsControls || !cardTransition.visibleFrame(of: card).contains(point) else { return }
        onCanvasClick?(point)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        updateSelectionMask()
        if !recordingHighlight && !selectionLocked && !showsControls && acceptsSelectionInput {
            let safe = window.flatMap { owner in
                owner.screen.map { owner.convertFromScreen($0.visibleFrame).intersection(bounds) }
            } ?? bounds
            let width = min(safe.width, hintContent.preferredWidth(for: 1))
            hintTransition.show(hint, at: CGRect(x: (safe.midX - width / 2).rounded(),
                                                  y: safe.minY + 24, width: width, height: 40))
            hintContent.frame = hint.bounds
        } else {
            hintTransition.hide(hint, animated: !recordingHighlight)
        }
        guard let target = cutoutFrame, showsControls else {
            cardTransition.hide(card)
            return
        }
        cardTransition.show(card, at: confirmationCardFrame(for: target))
        iconView.frame = CGRect(x: 14, y: 13, width: 30, height: 30)
        titleLabel.frame = CGRect(x: 52, y: 29, width: 144, height: 17)
        detailLabel.frame = CGRect(x: 52, y: 12, width: 144, height: 15)
        cancelButton.frame = CGRect(x: 198, y: 9, width: 60, height: 38)
        startButton.frame = CGRect(x: card.bounds.width - 144, y: 9, width: 136, height: 38)
    }
    @objc private func startRecording(_ sender: Any?) {
        guard acceptsSelectionInput, showsControls, selectionLocked else { return }
        onStart?()
    }
    @objc private func cancelSelection(_ sender: Any?) {
        guard acceptsSelectionInput, showsControls else { return }
        onCancel?()
    }

    /// An independent, full-screen shape keeps the outside dimmed while the
    /// confirmation card and its preview update. The chosen window is a hole.
    private func updateSelectionMask() {
        let visibleTarget = cutoutFrame?.intersection(bounds)
        let hasTarget = visibleTarget.map {
            !$0.isNull && !$0.isInfinite && $0.width > 1 && $0.height > 1
        } ?? false
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)
        var borderPath: CGPath?
        if hasTarget, let target = visibleTarget {
            maskPath.addRoundedRect(in: target.insetBy(dx: -1, dy: -1), cornerWidth: 9, cornerHeight: 9)
            borderPath = FramingGuides.brackets(
                in: target.insetBy(dx: 2, dy: 2),
                length: recordingHighlight ? 46 : 26, radius: 9,
                closed: selectionLocked && !recordingHighlight
            )
        }
        let previousMask = dimmingLayer.presentation()?.path ?? dimmingLayer.path
        let previousBorder = outlineLayer.presentation()?.path ?? outlineLayer.path
        let moves = previousBorder != nil && borderPath != nil && borderPath != outlineLayer.path
        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !recordingHighlight
        var ink = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { ink = SkyInk.action.cgColor }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimmingLayer.frame = bounds
        dimmingLayer.path = maskPath
        dimmingLayer.fillColor = NSColor.black.withAlphaComponent(
            recordingHighlight ? 0.48 : selectionLocked ? 0.35 : 0.27
        ).cgColor
        // A pale under-stroke keeps the same four marks legible over dark,
        // light and saturated windows. No full-screen pulse on confirmation.
        for stroke in [outlineLayer, rim] {
            stroke.frame = bounds
            stroke.path = borderPath
        }
        outlineLayer.lineWidth = selectionLocked ? 3 : 2
        outlineLayer.strokeColor = recordingHighlight ? NSColor.white.cgColor : ink
        rim.strokeColor = (recordingHighlight ? NSColor.black : NSColor.white).withAlphaComponent(0.76).cgColor
        rim.lineWidth = outlineLayer.lineWidth + 2
        CATransaction.commit()
        guard borderPath != nil, animated else {
            for stroke in [dimmingLayer, rim, outlineLayer] {
                stroke.removeAnimation(forKey: "glide")
                stroke.removeAnimation(forKey: "arrive")
            }
            return
        }
        if moves, let previousBorder, let borderPath, let previousMask {
            // Source every interrupted move from its live presentation path.
            for (layer, from, to) in [(dimmingLayer, previousMask, maskPath as CGPath),
                                     (outlineLayer, previousBorder, borderPath), (rim, previousBorder, borderPath)] {
                let glide = CABasicAnimation(keyPath: "path")
                glide.fromValue = from
                glide.toValue = to
                glide.duration = selectionLocked ? 0.16 : 0.21
                glide.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.2, 1)
                layer.add(glide, forKey: "glide")
            }
        } else if previousBorder == nil {
            let arrive = CABasicAnimation(keyPath: "opacity")
            arrive.fromValue = 0
            arrive.toValue = 1
            arrive.duration = 0.14
            for stroke in [rim, outlineLayer] { stroke.add(arrive, forKey: "arrive") }
        }
    }

    private func confirmationCardFrame(for target: CGRect) -> CGRect {
        let size = CGSize(width: 406, height: 56)
        let centerX = min(max(target.midX, size.width / 2 + 20), bounds.maxX - size.width / 2 - 20)
        let above = target.maxY + 14
        let below = target.minY - size.height - 14
        let y: CGFloat
        if below >= bounds.minY + 20 { y = below }
        else if above + size.height <= bounds.maxY - 20 { y = above }
        else { y = min(max(target.maxY - size.height - 22, bounds.minY + 20), bounds.maxY - size.height - 20) }
        return CGRect(x: centerX - size.width / 2, y: y, width: size.width, height: size.height)
    }
}
