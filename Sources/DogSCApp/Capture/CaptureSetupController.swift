import AppKit
import Combine
import CoreGraphics
import Foundation
import RecorderCore

/// The presentation-only surface used by `CaptureSetupController`.
///
/// Concrete AppKit selectors remain behind this surface. Capture target
/// identity and persisted configuration never live in a selector or overlay.
@MainActor
protocol CaptureSetupSelectorPresenting: AnyObject {
    var onDisplaySelect: ((CaptureDisplay, CaptureSelectionToken) -> Void)? { get set }
    var onDisplayStart: ((CaptureDisplay, CaptureSelectionToken) -> Void)? { get set }
    var onDisplayCancel: ((CaptureSelectionToken) -> Void)? { get set }
    var onWindowSelect: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)? { get set }
    var onWindowUnlock: ((CaptureSelectionToken) -> Void)? { get set }
    var onWindowStart: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)? { get set }
    var onWindowCancel: ((CaptureSelectionToken, ScreenCaptureAccessIssue?) -> Void)? { get set }
    var onDeviceSelect: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)? { get set }
    var onDeviceStart: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)? { get set }
    var onDeviceCancel: ((CaptureSelectionToken) -> Void)? { get set }
    var onDeviceRefresh: (() -> Void)? { get set }
    var onAreaSelectionChanged: ((NormalizedRect) -> Void)? { get set }

    func startDisplay(displays: [CaptureDisplay], token: CaptureSelectionToken)
    func startWindow(token: CaptureSelectionToken, intent: CaptureSelectionIntent)
    func startArea(
        displayID: UInt32?,
        token: CaptureSelectionToken,
        intent: CaptureSelectionIntent,
        initial: CaptureSelectionTarget?,
        completion: @escaping (CaptureSelectionToken, CaptureAreaSelectionOutcome) -> Void
    )
    func startDevice(
        devices: [CaptureDeviceInfo],
        displayID: UInt32?,
        token: CaptureSelectionToken
    )
    func updateScreenDevices(_ devices: [CaptureDeviceInfo])
    func stopAll()
    func stopAll(preservingRetiringSelections: Bool)
    func beginRecordingPresentation(configuration: CaptureConfiguration)
    func updateWindowRecordingGeometry(_ geometry: CaptureWindowGeometry?)
}

extension CaptureSetupSelectorPresenting {
    func stopAll(preservingRetiringSelections: Bool) { stopAll() }
}

@MainActor
final class CaptureSetupSelectorPresenter: CaptureSetupSelectorPresenting {
    var onDisplaySelect: ((CaptureDisplay, CaptureSelectionToken) -> Void)?
    var onDisplayStart: ((CaptureDisplay, CaptureSelectionToken) -> Void)?
    var onDisplayCancel: ((CaptureSelectionToken) -> Void)?
    var onWindowSelect: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)?
    var onWindowUnlock: ((CaptureSelectionToken) -> Void)?
    var onWindowStart: ((CaptureWindowInfo, CaptureSelectionToken) -> Void)?
    var onWindowCancel: ((CaptureSelectionToken, ScreenCaptureAccessIssue?) -> Void)?
    var onDeviceSelect: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)?
    var onDeviceStart: ((CaptureDeviceInfo, CaptureSelectionToken) -> Void)?
    var onDeviceCancel: ((CaptureSelectionToken) -> Void)?
    var onDeviceRefresh: (() -> Void)?
    /// Fired while the area selector's drag selection settles, before the
    /// explicit 开始录制 confirm. Lets the controller publish the area
    /// immediately so the start button is live without an extra step.
    var onAreaSelectionChanged: ((NormalizedRect) -> Void)?

    private let areaSelector: CaptureAreaSelector
    private let windowSelector: CaptureWindowSelector
    private let displaySelector: CaptureDisplaySelector
    private let deviceSelector: IOSDeviceCaptureSelector

    init(
        areaSelector: CaptureAreaSelector,
        windowSelector: CaptureWindowSelector,
        displaySelector: CaptureDisplaySelector,
        deviceSelector: IOSDeviceCaptureSelector
    ) {
        self.areaSelector = areaSelector
        self.windowSelector = windowSelector
        self.displaySelector = displaySelector
        self.deviceSelector = deviceSelector

        displaySelector.onSelect = { [weak self] in self?.onDisplaySelect?($0, $1) }
        displaySelector.onStart = { [weak self] in self?.onDisplayStart?($0, $1) }
        displaySelector.onCancel = { [weak self] in self?.onDisplayCancel?($0) }
        windowSelector.onSelect = { [weak self] in self?.onWindowSelect?($0, $1) }
        windowSelector.onUnlock = { [weak self] in self?.onWindowUnlock?($0) }
        windowSelector.onStart = { [weak self] in self?.onWindowStart?($0, $1) }
        windowSelector.onCancel = { [weak self] in self?.onWindowCancel?($0, $1) }
        deviceSelector.onSelect = { [weak self] in self?.onDeviceSelect?($0, $1) }
        deviceSelector.onStart = { [weak self] in self?.onDeviceStart?($0, $1) }
        deviceSelector.onCancel = { [weak self] in self?.onDeviceCancel?($0) }
        deviceSelector.onRefresh = { [weak self] in self?.onDeviceRefresh?() }
        areaSelector.onSelectionChanged = { [weak self] in
            self?.onAreaSelectionChanged?($0)
        }
    }

    convenience init() {
        self.init(
            areaSelector: CaptureAreaSelector(),
            windowSelector: CaptureWindowSelector(),
            displaySelector: CaptureDisplaySelector(),
            deviceSelector: IOSDeviceCaptureSelector()
        )
    }

    func startDisplay(displays: [CaptureDisplay], token: CaptureSelectionToken) {
        displaySelector.start(displays: displays, token: token)
    }

    func startWindow(token: CaptureSelectionToken, intent: CaptureSelectionIntent) {
        windowSelector.start(token: token, intent: intent)
    }

    func startArea(
        displayID: UInt32?,
        token: CaptureSelectionToken,
        intent: CaptureSelectionIntent,
        initial: CaptureSelectionTarget?,
        completion: @escaping (CaptureSelectionToken, CaptureAreaSelectionOutcome) -> Void
    ) {
        areaSelector.start(
            on: displayID,
            token: token,
            intent: intent,
            initial: initial,
            completion: completion,
            onSelectionChanged: onAreaSelectionChanged
        )
    }

    func startDevice(
        devices: [CaptureDeviceInfo],
        displayID: UInt32?,
        token: CaptureSelectionToken
    ) {
        deviceSelector.start(devices: devices, on: displayID, token: token)
    }

    func updateScreenDevices(_ devices: [CaptureDeviceInfo]) {
        deviceSelector.updateDevices(devices)
    }

    func stopAll() {
        stopAll(preservingRetiringSelections: false)
    }

    func stopAll(preservingRetiringSelections: Bool) {
        windowSelector.stop(preservingRetiringPanels: preservingRetiringSelections)
        displaySelector.stop(preservingRetiringPanels: preservingRetiringSelections)
        deviceSelector.stop()
        areaSelector.cancel(preservingRetiringPanels: preservingRetiringSelections)
        areaSelector.hideRecordingOverlay()
    }

    func beginRecordingPresentation(configuration: CaptureConfiguration) {
        displaySelector.stop(preservingRetiringPanels: true)
        deviceSelector.stop()
        if configuration.source == .window,
           let windowID = configuration.windowID {
            windowSelector.lockSelectionForRecording(windowID: windowID)
        } else {
            windowSelector.stop()
        }
        // 关闭选择器窗口（不触发取消回调），录制蒙版接管显示：确认选区后
        // 选框连续存在，不会等到录制开始才重新出现。
        areaSelector.dismissWithoutCompleting()
        if configuration.source == .area,
           let selection = configuration.area {
            areaSelector.showRecordingOverlay(
                selection: selection,
                on: configuration.displayID
            )
        } else {
            areaSelector.hideRecordingOverlay()
        }
    }

    func updateWindowRecordingGeometry(_ geometry: CaptureWindowGeometry?) {
        windowSelector.updateRecordingGeometry(geometry)
    }
}

@MainActor
struct CaptureSetupProviders {
    var displays: () -> [CaptureDisplay]
    var windows: () async throws -> [CaptureWindowInfo]
    var screenDevices: () -> [CaptureDeviceInfo]
    var readiness: (CaptureConfiguration, [CaptureDisplay]) -> CaptureReadiness
    var hasScreenRecordingPermission: () -> Bool
    var inputDevices: () async -> CaptureDeviceCatalog.Snapshot = { await CaptureDeviceCatalog.snapshotForUI() }

    static let live = CaptureSetupProviders(
        displays: { CaptureDisplay.available() },
        windows: { try await CaptureWindowInfo.available() },
        screenDevices: { CaptureDeviceCatalog.screenDevices() },
        readiness: { CaptureReadiness.current(configuration: $0, displays: $1) },
        hasScreenRecordingPermission: { CGPreflightScreenCaptureAccess() }
    )
}

/// Sole owner of setup configuration, target selection and selector
/// presentation. AppModel supplies only application routing callbacks and takes
/// an immutable `RecordingPlan` snapshot at the setup -> preparing boundary.
@MainActor
final class CaptureSetupController: ObservableObject {
    @Published private(set) var configuration: CaptureConfiguration
    @Published private(set) var availableDisplays: [CaptureDisplay]
    @Published private(set) var availableWindows: [CaptureWindowInfo] = []
    @Published private(set) var availableScreenDevices: [CaptureDeviceInfo]
    @Published private(set) var isRefreshingWindows = false
    @Published private(set) var readiness: CaptureReadiness

    var onScreenDevicesRefresh: (() -> Void)?
    private let usesCustomProviders: Bool
    var onStartRequested: (() -> Void)?
    var onError: ((String?) -> Void)?
    var onSelectionPresentationStarted: ((RecorderSourceMode) -> Void)?
    var onSelectionPresentationEnded: (() -> Void)?
    var onFocusRestorationRequested: (() -> Void)?
    var recorderDisplayID: (() -> UInt32?)?

    var selectedSource: RecorderSourceMode? { selection.state.selectedSource }
    var target: CaptureSelectionTarget? { selection.state.target }
    var selectionToken: CaptureSelectionToken? { selection.state.session?.token }
    var canStartRecording: Bool { selection.state.canStartRecording }
    var isPresentingSelection: Bool { presentationSource != nil }

    func inputDevices() async -> CaptureDeviceCatalog.Snapshot {
        await providers.inputDevices()
    }

    func framedTarget(for mode: RecorderSourceMode) -> CaptureSelectionTarget? {
        guard mode.allowsFraming, !isPresentingSelection, target?.source == mode else { return nil }
        return target
    }

    private let presenter: any CaptureSetupSelectorPresenting
    private let providers: CaptureSetupProviders
    private let isDesignReview: Bool
    private let selection = CaptureSelectionCoordinator()
    private let windowGeometryRuntime: CaptureWindowGeometryRuntime
    private var windowsRefreshToken: CaptureSelectionToken?
    private var focusRestorationGeneration: UInt64 = 0
    private var framingToken: CaptureSelectionToken?
    private var startRequestedToken: CaptureSelectionToken?
    private var presentationSource: RecorderSourceMode?
    private var selectionBaselineToken: CaptureSelectionToken?
    private var selectionBaselineConfiguration: CaptureConfiguration?
    private var selectionBaselineTarget: CaptureSelectionTarget?

    init(
        configuration: CaptureConfiguration = CaptureConfiguration(),
        presenter: (any CaptureSetupSelectorPresenting)? = nil,
        providers: CaptureSetupProviders? = nil,
        windowGeometryRuntime: CaptureWindowGeometryRuntime? = nil,
        isDesignReview: Bool = CommandLine.arguments.contains("--design-review")
    ) {
        let presenter = presenter ?? CaptureSetupSelectorPresenter()
        usesCustomProviders = providers != nil
        let providers = providers ?? .live
        let productConfiguration = Self.currentProductConfiguration(configuration)
        self.configuration = productConfiguration
        self.presenter = presenter
        self.providers = providers
        self.windowGeometryRuntime = windowGeometryRuntime ?? CaptureWindowGeometryRuntime()
        self.isDesignReview = isDesignReview
        let displays = providers.displays()
        availableDisplays = displays
        // Live CMIO/AVCapture screen-device discovery is slow; defer it to the
        // existing background catalog refresh at cold launch (and refresh on
        // demand when the user opens the device picker). Injected test
        // providers still populate synchronously.
        availableScreenDevices = usesCustomProviders ? providers.screenDevices() : []
        readiness = providers.readiness(productConfiguration, displays)

        selection.onStateChange = { [weak self] _ in
            self?.objectWillChange.send()
        }
        wirePresenterCallbacks()
        self.windowGeometryRuntime.onChange = { [weak self] geometry in
            self?.presenter.updateWindowRecordingGeometry(geometry)
        }
        presenter.updateScreenDevices(availableScreenDevices)
    }

    func selectSource(_ source: RecorderSourceMode, intent: CaptureSelectionIntent = .record) {
        guard intent == .record || source.allowsFraming else { return }
        if intent == .record, framedTarget(for: source) != nil, let token = selectionToken {
            requestStart(token: token)
            return
        }
        focusRestorationGeneration &+= 1
        let baselineConfiguration = configuration
        let baselineTarget = selection.state.target
        let session = selection.choose(source)
        selectionBaselineToken = session.token
        selectionBaselineConfiguration = baselineConfiguration
        selectionBaselineTarget = baselineTarget
        startRequestedToken = nil
        stopPresentation()
        framingToken = intent == .frame ? session.token : nil
        // Resolve the originating screen before hiding the setup window.
        let requestedDisplayID = recorderDisplayID?()
        presentationSource = source
        onSelectionPresentationStarted?(source)

        var updated = configuration
        updated.source = source.captureSource
        if source != .window {
            updated.selectedApplicationBundleIdentifier = nil
            updated.selectedApplicationName = nil
            if updated.systemAudioScope == .selectedApplication {
                updated.systemAudioScope = .all
            }
        }
        clearTarget(for: source, in: &updated)
        publishConfiguration(updated)
        onError?(nil)

        switch source {
        case .display:
            availableDisplays = providers.displays()
            presenter.startDisplay(displays: availableDisplays, token: session.token)
        case .window:
            refreshWindows(token: session.token)
            presenter.startWindow(token: session.token, intent: intent)
        case .area:
            availableDisplays = providers.displays()
            presenter.startArea(
                displayID: requestedDisplayID,
                token: session.token,
                intent: intent,
                initial: baselineTarget
            ) { [weak self] token, outcome in
                self?.completeAreaSelection(
                    token: token,
                    outcome: outcome
                )
            }
        case .device:
            refreshScreenDevices()
            presenter.startDevice(
                devices: availableScreenDevices,
                displayID: requestedDisplayID,
                token: session.token
            )
        }
    }

    /// Reuse the same selection state and target materialization as the bar.
    /// Never trigger onStartRequested, and never choose a fallback window.
    func prepareVisibleTarget(_ source: RecorderSourceMode, id: UInt32?,
                              stillVisible: @MainActor () -> Bool) async throws {
        guard stillVisible(), !isPresentingSelection, providers.hasScreenRecordingPermission() else {
            throw RecordingPlanError.targetDoesNotMatchConfiguration
        }
        // A display or region has no owning app. Do not implicitly switch
        // window-only audio to the whole desktop, even in the native picker.
        if configuration.recordsSystemAudio, configuration.systemAudioScope == .selectedApplication, source != .window {
            throw RecordingPlanError.targetDoesNotMatchConfiguration
        }
        if id == nil, source.allowsFraming {
            selectSource(source, intent: .frame)
            return
        }
        let original = configuration
        let token = selectionToken
        let target: CaptureSelectionTarget
        var window: CaptureWindowInfo?
        switch source {
        case .display:
            let displays = providers.displays()
            guard let display = displays.first(where: { id == nil ? displays.count == 1 : $0.id == id }) else {
                throw RecordingPlanError.displayUnavailable
            }
            availableDisplays = displays
            target = .display(id: display.id, name: display.name)
        case .window:
            guard let id, let chosen = try await providers.windows().first(where: { $0.id == id }) else {
                throw RecordingPlanError.windowUnavailable
            }
            window = chosen
            target = .window(id: chosen.id, name: chosen.pickerLabel,
                applicationBundleIdentifier: chosen.applicationBundleIdentifier, applicationName: chosen.applicationName)
        default: throw RecordingPlanError.targetDoesNotMatchConfiguration
        }
        try Task.checkCancellation()
        let candidate = target.materializing(in: original)
        guard stillVisible(), !isPresentingSelection, selectionToken == token, configuration == original,
              !original.recordsSystemAudio || original.systemAudioScope == candidate.systemAudioScope else {
            throw RecordingPlanError.targetDoesNotMatchConfiguration
        }
        let session = selection.choose(source)
        startRequestedToken = nil
        if let window { availableWindows = availableWindows.filter { $0.id != window.id } + [window] }
        guard confirm(target, token: session.token) else { throw RecordingPlanError.targetDoesNotMatchConfiguration }
    }

    func replaceConfiguration(_ replacement: CaptureConfiguration) {
        publishConfiguration(replacement)
        refreshReadiness()
    }

    func setResolutionLimit(_ limit: CaptureResolutionLimit) {
        var updated = configuration
        updated.captureResolutionLimit = limit
        publishConfiguration(updated)
        refreshReadiness()
    }

    func setCaptureCodec(_ codec: CaptureCodec) {
        var updated = configuration
        updated.captureCodec = codec
        publishConfiguration(updated)
        refreshReadiness()
    }

    func setSystemAudio(enabled: Bool, scope: SystemAudioScope? = nil) {
        var updated = configuration
        updated.recordsSystemAudio = enabled
        if let scope { updated.systemAudioScope = scope }
        publishConfiguration(updated)
    }

    func setCamera(_ device: CaptureDeviceInfo?) {
        var updated = configuration
        let deviceChanged = updated.cameraDeviceID != device?.id
        updated.recordsCamera = device != nil
        updated.cameraDeviceID = device?.id
        updated.cameraDeviceName = device?.name
        if device == nil || deviceChanged {
            updated.cameraCaptureResolution = nil
        }
        publishConfiguration(updated)
    }

    func setCameraCaptureResolution(_ resolution: CameraCaptureResolution?) {
        guard configuration.recordsCamera else { return }
        var updated = configuration
        updated.cameraCaptureResolution = resolution
        publishConfiguration(updated)
    }

    @discardableResult
    func clearCamera(ifMatching deviceID: String?) -> Bool {
        guard configuration.cameraDeviceID == deviceID else { return false }
        setCamera(nil)
        return true
    }

    func setMicrophone(_ device: CaptureDeviceInfo?) {
        var updated = configuration
        updated.recordsMicrophone = device != nil
        updated.microphoneDeviceID = device?.id
        updated.microphoneDeviceName = device?.name
        publishConfiguration(updated)
    }

    @discardableResult
    func clearMicrophone(ifMatching deviceID: String?) -> Bool {
        guard configuration.microphoneDeviceID == deviceID else { return false }
        setMicrophone(nil)
        return true
    }

    func setSurfaceVisibility(hidesDesktopFiles: Bool? = nil, hidesDock: Bool? = nil) {
        var updated = configuration
        if let hidesDesktopFiles { updated.hidesDesktopFiles = hidesDesktopFiles }
        if let hidesDock { updated.hidesDock = hidesDock }
        publishConfiguration(updated)
    }

    func refreshReadiness() {
        availableDisplays = providers.displays()
        // Preferences may change in Settings while the recording island is hidden.
        publishConfiguration(configuration)
        readiness = providers.readiness(configuration, availableDisplays)
    }

    func refreshScreenDevices() {
        // Opening the picker must not block on the hardware driver. Live
        // scans share the connection observer's cancellation and teardown.
        if !usesCustomProviders, let onScreenDevicesRefresh {
            onScreenDevicesRefresh()
        } else {
            _ = updateScreenDevices(providers.screenDevices())
        }
    }

    /// Returns the disconnected selected device ID so the hardware owner can
    /// release that endpoint without making setup depend on a recorder.
    @discardableResult
    func updateScreenDevices(_ devices: [CaptureDeviceInfo]) -> String? {
        availableScreenDevices = devices
        presenter.updateScreenDevices(devices)
        guard let selectedID = configuration.deviceID,
              !devices.contains(where: { $0.id == selectedID }) else { return nil }

        if case let .ready(session, .device(id: targetID, name: _)) = selection.state,
           targetID == selectedID {
            _ = selection.unlock(token: session.token)
        }
        var updated = configuration
        updated.deviceID = nil
        updated.deviceName = nil
        publishConfiguration(updated)
        return selectedID
    }

    func makeRecordingPlan(pointerCaptureFrame: CGRect) throws -> RecordingPlan {
        guard let target else {
            throw RecordingPlanError.targetDoesNotMatchConfiguration
        }
        return try RecordingPlan(
            target: target,
            configuration: configuration,
            pointerCaptureFrame: pointerCaptureFrame
        )
    }

    func beginRecordingPresentation(for plan: RecordingPlan) {
        presenter.beginRecordingPresentation(configuration: plan.configuration)
        if case let .window(id, _, _, _) = plan.target {
            windowGeometryRuntime.start(
                windowID: id,
                initialFrame: plan.pointerCaptureFrame,
                pollInterval: .milliseconds(250)
            )
        } else {
            windowGeometryRuntime.stop()
        }
    }

    func pointerFrameSource(for plan: RecordingPlan) -> PointerCaptureFrameSource {
        guard case let .window(id, _, _, _) = plan.target else {
            return .fixed(plan.pointerCaptureFrame)
        }
        return .trackedWindow(windowID: id, initialFrame: plan.pointerCaptureFrame) { [weak self] windowID in
            self?.windowGeometryRuntime.frame(for: windowID)
        }
    }

    func stopPresentation(preservingRetiringSelections: Bool = false) {
        framingToken = nil
        windowsRefreshToken = nil
        isRefreshingWindows = false
        windowGeometryRuntime.stop()
        presenter.stopAll(preservingRetiringSelections: preservingRetiringSelections)
        if presentationSource != nil {
            presentationSource = nil
            onSelectionPresentationEnded?()
        }
    }

    /// The selector may already have closed before AppModel's synchronous
    /// preflight refuses to start. Keep the confirmed target available to retry.
    func recordingStartDidNotProceed() {
        guard startRequestedToken != nil else { return }
        startRequestedToken = nil
        stopPresentation()
        restoreFocus(allowingSelectedSource: true)
    }

    func reset() {
        focusRestorationGeneration &+= 1
        startRequestedToken = nil
        selectionBaselineToken = nil
        selectionBaselineConfiguration = nil
        selectionBaselineTarget = nil
        _ = selection.reset()
        // Invalidate the semantic session before closing AppKit surfaces.
        // Some selectors synchronously report cancellation while stopping;
        // those callbacks must already be stale and therefore be ignored.
        stopPresentation()
    }

    private func wirePresenterCallbacks() {
        presenter.onAreaSelectionChanged = { [weak self] rect in
            guard let self, presentationSource == .area, framingToken == nil else { return }
            // Manual preselection remains a draft until explicitly confirmed.
            var updated = self.configuration
            updated.source = .area
            updated.area = rect.constrained()
            self.publishConfiguration(updated)
        }
        presenter.onDisplaySelect = { [weak self] display, token in
            _ = self?.confirmDisplay(display, token: token)
        }
        presenter.onDisplayStart = { [weak self] display, token in
            guard self?.confirmDisplay(display, token: token) == true else { return }
            self?.requestStart(token: token)
        }
        presenter.onDisplayCancel = { [weak self] token in self?.cancel(token: token) }
        presenter.onWindowSelect = { [weak self] window, token in
            guard let self, presentationSource == .window, framingToken != token else { return }
            _ = confirmWindow(window, token: token)
        }
        presenter.onWindowUnlock = { [weak self] token in
            guard let self, presentationSource == .window, selection.unlock(token: token) else { return }
            var updated = configuration
            clearTarget(for: .window, in: &updated)
            publishConfiguration(updated)
            onError?(nil)
        }
        presenter.onWindowStart = { [weak self] window, token in
            guard let self, presentationSource == .window, confirmWindow(window, token: token) else { return }
            if framingToken == token {
                finishFraming(token: token)
            } else if isDesignReview {
                presenter.beginRecordingPresentation(configuration: configuration)
            } else {
                requestStart(token: token)
            }
        }
        presenter.onWindowCancel = { [weak self] token, issue in
            self?.cancel(token: token, errorMessage: issue?.localizedDescription)
        }
        presenter.onDeviceSelect = { [weak self] device, token in
            _ = self?.confirmDevice(device, token: token)
        }
        presenter.onDeviceStart = { [weak self] device, token in
            guard self?.confirmDevice(device, token: token) == true else { return }
            self?.requestStart(token: token)
        }
        presenter.onDeviceCancel = { [weak self] token in self?.cancel(token: token) }
        presenter.onDeviceRefresh = { [weak self] in self?.refreshScreenDevices() }
    }

    private func completeAreaSelection(
        token: CaptureSelectionToken,
        outcome: CaptureAreaSelectionOutcome
    ) {
        guard presentationSource == .area else { return }
        guard selection.isCurrent(token) else { return }
        switch outcome {
        case .cancelled:
            cancel(token: token)
        case let .displayUnavailable(requestedID):
            let message = requestedID == nil
                ? "没有找到可用于区域录制的显示器。"
                : "用于区域录制的显示器已断开，请重新选择。"
            cancel(token: token, errorMessage: message)
        case let .selected(result):
            let target = CaptureSelectionTarget.area(
                displayID: result.display.id,
                displayName: result.display.name,
                rect: result.rect
            )
            guard confirm(target, token: token) else { return }
            if framingToken == token {
                finishFraming(token: token)
            } else {
                requestStart(token: token)
            }
        }
    }

    private func finishFraming(token: CaptureSelectionToken) {
        guard framingToken == token, selection.isCurrent(token), target != nil else { return }
        selectionBaselineToken = nil
        selectionBaselineConfiguration = nil
        selectionBaselineTarget = nil
        stopPresentation(preservingRetiringSelections: true)
        restoreFocus(allowingSelectedSource: true)
    }

    private func confirmDisplay(
        _ display: CaptureDisplay,
        token: CaptureSelectionToken
    ) -> Bool {
        confirm(.display(id: display.id, name: display.name), token: token)
    }

    private func confirmWindow(
        _ window: CaptureWindowInfo,
        token: CaptureSelectionToken
    ) -> Bool {
        guard selection.isCurrent(token) else { return false }
        if framingToken == token, configuration.recordsSystemAudio, configuration.systemAudioScope == .selectedApplication,
           window.applicationBundleIdentifier == nil {
            cancel(token: token, errorMessage: "没有找到所选窗口所属的 App")
            return false
        }
        availableWindows = availableWindows.filter { $0.id != window.id } + [window]
        return confirm(
            .window(
                id: window.id,
                name: window.pickerLabel,
                applicationBundleIdentifier: window.applicationBundleIdentifier,
                applicationName: window.applicationName
            ),
            token: token
        )
    }

    private func confirmDevice(
        _ device: CaptureDeviceInfo,
        token: CaptureSelectionToken
    ) -> Bool {
        confirm(.device(id: device.id, name: device.name), token: token)
    }

    @discardableResult
    private func confirm(
        _ target: CaptureSelectionTarget,
        token: CaptureSelectionToken
    ) -> Bool {
        guard selection.isCurrent(token), selectedSource == target.source else { return false }
        if selection.state.target != target,
           !selection.confirm(target, token: token) {
            return false
        }
        publishConfiguration(target.materializing(in: configuration))
        if target.source == .display || target.source == .area {
            refreshReadiness()
        }
        onError?(nil)
        return true
    }

    private func requestStart(token: CaptureSelectionToken) {
        guard selection.isCurrent(token), target != nil,
              startRequestedToken != token else { return }
        startRequestedToken = token
        if selectionBaselineToken == token {
            selectionBaselineToken = nil
            selectionBaselineConfiguration = nil
            selectionBaselineTarget = nil
        }
        onStartRequested?()
    }

    private func cancel(
        token: CaptureSelectionToken,
        errorMessage: String? = nil
    ) {
        guard let source = selection.state.session?.source, presentationSource == source,
              selection.cancel(token: token) else { return }
        startRequestedToken = nil
        let baselineConfiguration = selectionBaselineToken == token
            ? selectionBaselineConfiguration
            : nil
        let baselineTarget = selectionBaselineToken == token
            ? selectionBaselineTarget
            : nil
        selectionBaselineToken = nil
        selectionBaselineConfiguration = nil
        selectionBaselineTarget = nil
        stopPresentation(preservingRetiringSelections: true)
        if let baselineConfiguration {
            publishConfiguration(baselineConfiguration)
        } else {
            var updated = configuration
            clearTarget(for: source, in: &updated)
            publishConfiguration(updated)
        }
        if let baselineTarget {
            let restoredSession = selection.choose(baselineTarget.source)
            _ = selection.confirm(baselineTarget, token: restoredSession.token)
        }
        refreshReadiness()
        onError?(errorMessage)
        restoreFocus(allowingSelectedSource: baselineTarget != nil)
    }

    private func refreshWindows(token: CaptureSelectionToken) {
        guard selection.isCurrent(token) else { return }
        windowsRefreshToken = token
        isRefreshingWindows = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let windows = try await providers.windows()
                guard selection.isCurrent(token) else { return }
                availableWindows = windows
            } catch {
                guard selection.isCurrent(token), selectedSource == .window else { return }
                if let issue = error as? ScreenCaptureAccessIssue {
                    cancel(token: token, errorMessage: issue.localizedDescription)
                } else if !providers.hasScreenRecordingPermission() {
                    onError?("需要屏幕录制权限才能读取窗口列表。授权后请重新启动应用。")
                } else {
                    onError?(String(format: appLocalized("读取窗口列表失败：%@"), error.localizedDescription))
                }
            }
            if windowsRefreshToken == token {
                windowsRefreshToken = nil
                isRefreshingWindows = false
            }
        }
    }

    private func restoreFocus(allowingSelectedSource: Bool) {
        focusRestorationGeneration &+= 1
        let generation = focusRestorationGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  focusRestorationGeneration == generation,
                  allowingSelectedSource || selectedSource == nil else { return }
            onFocusRestorationRequested?()
        }
    }

    private func publishConfiguration(_ replacement: CaptureConfiguration) {
        let normalized = Self.currentProductConfiguration(replacement)
        guard normalized != configuration else { return }
        configuration = normalized
    }

    /// REC-001 / EXP-002: projects created by older builds may legitimately
    /// keep 90/120 FPS metadata for playback compatibility, but opening one
    /// must never leak that historical value into the next live recording.
    /// The setup controller is the production recording boundary, so every
    /// configuration entering it is normalized instead of merely hiding the
    /// unsupported choices in the menu.
    private static func currentProductConfiguration(
        _ configuration: CaptureConfiguration
    ) -> CaptureConfiguration {
        var normalized = configuration
        let raw = UserDefaults.standard.integer(forKey: AppPreferences.recordingFrameRateKey)
        normalized.captureFrameRate = configuration.source.capturesDesktop
            ? CaptureStreamTimingPolicy.target(raw) : .captureEncodingQualityTarget
        return normalized
    }

    private func clearTarget(
        for source: RecorderSourceMode,
        in configuration: inout CaptureConfiguration
    ) {
        switch source {
        case .display:
            configuration.displayID = nil
            configuration.displayName = nil
        case .window:
            configuration.windowID = nil
            configuration.windowName = nil
            configuration.selectedApplicationBundleIdentifier = nil
            configuration.selectedApplicationName = nil
        case .area:
            configuration.area = nil
        case .device:
            configuration.deviceID = nil
            configuration.deviceName = nil
        }
    }
}
