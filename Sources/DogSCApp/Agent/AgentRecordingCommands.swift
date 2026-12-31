import AppKit
import RecorderCore

/// The capture UI owns device choice, permissions, countdown, track clocks
/// and finalization. The bridge can only operate that same visible setup.
@MainActor
protocol AgentRecordingDevice: AnyObject {
    var recordingSnapshot: AgentRecordingCommands.Snapshot { get }
    func prepareAgentTarget(_ source: RecorderSourceMode, id: UInt32?) async throws
    func startRecording()
    func toggleRecordingPause()
    func stopAgentRecording()
    func openAgentTake()
}

@MainActor
final class AgentRecordingCommands {
    typealias Failure = AgentBridgeServer.BridgeError

    struct Snapshot {
        var phase: AppPhase
        var visible = false
        var setup: CaptureConfiguration?
        var displays: [CaptureDisplay] = []
        var selecting = false
        var canPrepare = false
        var unavailable: String?
        var active: RecordingRunID?
        var completed: RecordingRunID?
        var project: URL?
        var paused = false
        var transitioning = false
        var stopping = false
        var resolving = false
        var editorReady = false
        var canEdit = false
        var error: String?
    }

    private struct Plan {
        let id = UUID()
        let configuration: CaptureConfiguration
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    }
    private weak var plannedDevice: (any AgentRecordingDevice)?
    private var plan: Plan?
    private weak var owner: (any AgentRecordingDevice)?
    private var started: (plan: UUID, run: RecordingRunID)?

    func prepare(_ params: [String: Any], on device: any AgentRecordingDevice) async throws -> [String: Any] {
        let s = device.recordingSnapshot
        guard s.phase == .setup, s.visible, s.canPrepare, !s.selecting else {
            throw Failure(message: "Show the DogSC recording bar and finish setup before selecting a recording target.")
        }
        let source: RecorderSourceMode
        switch params["source"] as? String {
        case "window": source = .window
        case "display": source = .display
        case "area": source = .area
        default: throw Failure(message: "Use window, display or area.")
        }
        var id: UInt32?
        if let value = params["targetId"] {
            guard source != .area, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let exact = UInt32(exactly: number.doubleValue), exact > 0 else {
                throw Failure(message: "A window or display targetId must be a positive integer.")
            }
            id = exact
        }
        try Task.checkCancellation()
        plan = nil
        try await device.prepareAgentTarget(source, id: id)
        return status(device)
    }

    func perform(_ method: String, _ params: [String: Any], on device: any AgentRecordingDevice) throws -> [String: Any] {
        let state = device.recordingSnapshot
        let owned = owner === device ? started : nil
        let matches = owned.map { $0.run == state.active || $0.run == state.completed } ?? false
        func id(_ key: String) throws -> UUID {
            guard let raw = params[key] as? String, let value = UUID(uuidString: raw) else {
                throw Failure(message: "Use the current \(key) returned by DogSC.")
            }
            return value
        }
        switch method {
        case "recording.status":
            if params["recordingId"] != nil {
                let requested = try id("recordingId")
                guard requested == owned?.run.rawValue else { throw wrongRun }
                if !matches {
                    // A failed countdown/preparation can return straight to setup.
                    return ["state": "ended", "recordingId": requested.uuidString, "editorReady": false,
                            "message": state.phase == .setup ? state.error ?? "The take ended." : "The take is no longer current."]
                }
            }
        case "recording.start":
            let requested = try id("planId")
            if matches, requested == owned?.plan { break } // Lost response, same take.
            guard plannedDevice === device, let plan, requested == plan.id,
                  ContinuousClock.now < plan.deadline, state.phase == .setup, state.visible,
                  state.unavailable == nil, state.setup == plan.configuration else {
                throw Failure(message: "Recording plan expired or changed. Nothing started. Recheck recording_status and the user's requested target and tracks.")
            }
            self.plan = nil
            device.startRecording()
            let after = device.recordingSnapshot
            guard let run = after.active, after.phase == .preparing || after.phase == .recording else {
                throw Failure(message: after.error ?? "DogSC could not start the selected recording. Check the visible recording bar.")
            }
            owner = device
            started = (plan.id, run)
        case "recording.control":
            guard try id("recordingId") == owned?.run.rawValue, matches else { throw wrongRun }
            switch params["action"] as? String {
            case "stop":
                if !state.stopping, state.phase == .recording || state.phase == .preparing { device.stopAgentRecording() }
            case "pause", "resume":
                guard state.phase == .recording else { throw Failure(message: "The take is not recording.") }
                let pause = params["action"] as? String == "pause"
                if !state.transitioning, state.paused != pause { device.toggleRecordingPause() }
            case "edit":
                if state.phase == .editor || state.resolving { break }
                guard state.phase == .recordingComplete, state.canEdit else {
                    throw Failure(message: "Wait for the take to finish and resolve any open dialog or busy editor before editing it.")
                }
                device.openAgentTake()
            default: throw Failure(message: "Use pause, resume, stop or edit.")
            }
        default: throw Failure(message: "Unknown recording command.")
        }
        return status(device)
    }

    private var wrongRun: Failure {
        Failure(message: "This automation take is not current. Manual recordings and other takes were left unchanged.")
    }

    private func status(_ device: any AgentRecordingDevice) -> [String: Any] {
        let s = device.recordingSnapshot
        var result: [String: Any] = ["visible": s.visible, "canStart": false, "editorReady": false]
        if s.phase == .setup {
            if s.selecting {
                plan = nil
                result["state"] = "selecting"
                return result
            }
            if s.canPrepare {
                result["displays"] = s.displays.map { ["id": $0.id, "name": $0.name, "width": $0.width, "height": $0.height] as [String: Any] }
            }
            guard s.visible, let setup = s.setup, s.unavailable == nil else {
                plan = nil
                result["state"] = "needsSetup"
                result["message"] = s.unavailable ?? "Show the recording bar and select a target."
                return result
            }
            if plannedDevice !== device || plan?.configuration != setup || (plan?.deadline ?? .now) <= .now {
                plannedDevice = device
                plan = Plan(configuration: setup)
            }
            result["state"] = "ready"
            result["canStart"] = true
            result["planId"] = plan?.id.uuidString
            result["source"] = setup.source.rawValue
            result["target"] = setup.windowName ?? setup.displayName ?? setup.deviceName ?? ""
            result["application"] = setup.selectedApplicationName
            result["windowId"] = setup.windowID
            result["displayId"] = setup.displayID
            if let rect = setup.area {
                result["area"] = ["x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height]
            }
            result["frameRate"] = setup.captureFrameRate.rawValue
            result["microphone"] = setup.recordsMicrophone
            result["camera"] = setup.recordsCamera
            result["systemAudio"] = setup.recordsSystemAudio
            if setup.recordsSystemAudio { result["systemAudioScope"] = String(describing: setup.systemAudioScope) }
            return result
        }

        plan = nil
        let state: String = switch s.phase {
        case .setup: "needsSetup"
        case .preparing: s.stopping ? "finishing" : "preparing"
        case .recording: s.transitioning ? "transitioning" : s.paused ? "paused" : "recording"
        case .finishing: "finishing"
        case .recordingComplete: s.resolving ? "opening" : "completed"
        case .editor: s.editorReady ? "editorReady" : "opening"
        }
        result["state"] = state
        guard owner === device, let run = started?.run, s.active == run || s.completed == run else {
            result["controlled"] = false
            if s.phase == .editor {
                result["state"] = "needsSetup"
                result["message"] = "Show the recording bar with app_launch(showRecorder: true)."
            }
            return result
        }
        result["controlled"] = true
        result["recordingId"] = run.rawValue.uuidString
        if s.completed == run {
            result["projectPath"] = s.project?.standardizedFileURL.path
            result["editorReady"] = s.editorReady
            result["canEdit"] = s.canEdit
            result["warning"] = s.error
        }
        return result
    }
}

extension AppModel: AgentRecordingDevice {
    var recordingSnapshot: AgentRecordingCommands.Snapshot {
        let visible = WindowCoordinator.isRecorderVisible
        var snapshot = AgentRecordingCommands.Snapshot(phase: phase, visible: visible, active: recordingRuns.active?.id,
            paused: isRecordingPaused, transitioning: isPauseTransitioning || stopRequestedDuringPauseTransition,
            resolving: isResolvingCompletedRecording, error: errorMessage)
        snapshot.stopping = phase == .preparing && stopAfterPreparation != nil && snapshot.active == stopAfterPreparation
        if phase == .setup {
            snapshot.selecting = captureSetup.isPresentingSelection
            if !visible || cameraStudioIsPresented || showsRequiredPermissionGate {
                snapshot.unavailable = "Show the DogSC recording bar and complete permissions in DogSC."
            } else if WindowCoordinator.projectChangeRequiresWaiting || NSApp.modalWindow != nil ||
                        pendingRecordingRestartTask != nil {
                snapshot.unavailable = "DogSC is busy. Finish the current operation first."
            } else {
                snapshot.canPrepare = !snapshot.selecting
                snapshot.displays = availableDisplays
                if let target = captureSetup.target, recorderStartAvailability == .ready, !snapshot.selecting,
                   target.materializing(in: configuration) == configuration {
                    snapshot.setup = configuration
                } else {
                    snapshot.unavailable = "Select a target in DogSC and wait for the selected inputs to become ready."
                }
            }
        }
        if phase == .recordingComplete || phase == .editor,
           let completedTake, AgentProjectCommands.sameProject(currentSession?.packageURL, completedTake.package) {
            snapshot.completed = completedTake.run
            snapshot.project = completedTake.package
            snapshot.canEdit = phase == .recordingComplete && recordingURL != nil && !isResolvingCompletedRecording &&
                !AppDialogPresenter.isPresenting && NSApp.modalWindow == nil && !AgentChatModel.shared.isRunning &&
                !AgentBridgeServer.shared.hasActiveRequests && WindowCoordinator.activeEditorModel?.editorMediaIsBusy != true
            snapshot.editorReady = phase == .editor && WindowCoordinator.activeEditorModel === self &&
                AgentBridgeServer.shared.isPrepared(for: editorSessionID)
        }
        return snapshot
    }

    func prepareAgentTarget(_ source: RecorderSourceMode, id: UInt32?) async throws {
        try await captureSetup.prepareVisibleTarget(source, id: id) { [weak self] in
            guard let self, WindowCoordinator.recorderModel === self else { return false }
            return self.recordingSnapshot.canPrepare && !AgentProjectCommands.shared.terminating
        }
    }

    func stopAgentRecording() {
        if phase == .recording { stopRecording(); return }
        guard phase == .preparing, let run = recordingRuns.active else { return }
        // Cancel the lead-in before any writers start. Once a writer may own
        // media, finish its normal startup and close that same run cleanly.
        stopAfterPreparation = run.id
        switch recorderTransitionStage {
        case .countdown, .checkingPermissions: preparationTask?.cancel()
        default: break
        }
    }

    func openAgentTake() { editCompletedRecording() }
}
