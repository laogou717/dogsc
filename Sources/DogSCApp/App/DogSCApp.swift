import AppKit
import RecorderCore
import Combine
import CoreGraphics
import SwiftUI

let recorderMainWindowIdentifier = NSUserInterfaceItemIdentifier(
    "cn.laogou.dogsc.main-window"
)

/// FOC-001: an inactive SwiftUI hosting view normally consumes the activation
/// click before its timeline/control receives it. The editor explicitly
/// accepts that first mouse so the same click both restores key status and
/// performs the intended edit after a notification or another app took focus.
private final class EditorFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The toolbar extends under the native title bar. A first click on its
    // controls must not also qualify as a Window Server drag.
    override var mouseDownCanMoveWindow: Bool { false }
}

@main
enum DogSCApplication {
    @MainActor
    static func main() {
        // Resolve the saved language before constructing any presentation.
        _ = AppLanguageSettings.shared
        // SceneBuilder cannot conditionally apply newer scene modifiers.
        // Choose the host before creating the one application delegate.
        if #available(macOS 15.0, *) {
            DogSCModernApp.main()
        } else {
            DogSCApp.main()
        }
    }
}

private struct DogSCApp: App {
    @NSApplicationDelegateAdaptor(DogSCApplicationDelegate.self)
    private var applicationDelegate

    var body: some Scene { DogSCSettingsScene() }
}

@available(macOS 15.0, *)
private struct DogSCModernApp: App {
    @NSApplicationDelegateAdaptor(DogSCApplicationDelegate.self)
    private var applicationDelegate

    var body: some Scene {
        DogSCSettingsScene()
            // AppKit owns launch and Dock reopening. Settings is never a
            // default or restored main window, even with old saved state.
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
    }
}

private struct DogSCSettingsScene: Scene {
    @ObservedObject private var guideAccess = FirstLaunchGuideAccess.shared
    @AppStorage(RecordingSourceCanvasBadge.visibilityKey) private var showsRecordingName = false

    var body: some Scene {
        // The normal app owns no SwiftUI-created main window. A dedicated
        // RecorderPanelController presents the compact recorder surface, while
        // EditorWindowController continues to own the full editor window.
        Settings { AppSettingsView() }
        .commands {
            // There is no Help Book. Do not recreate a dead Help command
            // when SwiftUI rebuilds the menu for a nonactivating panel.
            CommandGroup(replacing: .help) {}
            CommandGroup(replacing: .appSettings) {
                Button(appLocalized("设置…")) {
                    AppSettingsWindowController.shared.show()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // Declare this with the scene so SwiftUI retains it when rebuilding
            // the application menu for a different AppKit key window.
            CommandGroup(after: .appSettings) {
                Button(appLocalized("首次使用引导…")) {
                    WindowCoordinator.showFirstLaunchGuide()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!guideAccess.isAvailable)
            }
            CommandGroup(after: .toolbar) {
                Button(appLocalized("显示 / 隐藏素材面板")) {
                    EditorMenuBridge.shared.toggleLibraryRequest.send()
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
                Button(appLocalized("显示 / 隐藏检查器")) {
                    EditorMenuBridge.shared.toggleInspectorRequest.send()
                }
                Toggle(appLocalized("在预览中显示录制名称"), isOn: $showsRecordingName)

                Button(appLocalized("让 AI 修改…")) {
                    EditorMenuBridge.shared.quickPromptRequest.send()
                }
                .keyboardShortcut("k", modifiers: .command)
                Divider()
                Button(appLocalized("快捷键速查")) {
                    EditorMenuBridge.shared.shortcutCheatsheetRequest.send()
                }
                .keyboardShortcut("/", modifiers: .command)
            }
        }
        .environment(\.locale, AppLocalization.shared.locale)
    }

}

/// The menu and settings entry share the same recording-phase gate.
@MainActor
final class FirstLaunchGuideAccess: ObservableObject {
    static let shared = FirstLaunchGuideAccess()
    @Published var isAvailable = false
}

/// AppKit drives the window bounds. The leading controls fit those bounds
/// and the native shadow follows one continuous, opaque silhouette.
struct RecorderMainWindowRoot: View {
    @ObservedObject var model: AppModel
    let phase: AppPhase
    var onWindowLayoutChange: @MainActor (CGSize) -> Void = { _ in }

    var body: some View {
        ZStack {
            switch phase {
            case .setup:
                SetupView(model: model).transition(.barControls)
            case .preparing:
                if case let .countdown(seconds) = model.recorderTransitionStage {
                    RecorderLeadInBar(seconds: seconds, cancel: model.cancelRecordingCountdown,
                                      skip: model.skipRecordingCountdown)
                        .transition(.barControls)
                } else {
                    RecorderPhaseProgressView(
                        title: model.recorderTransitionStage.title,
                        accessibilityIdentifier: RecorderAccessibilityID.phasePreparing
                    )
                }
            case .recording:
                RecordingBar(model: model).transition(.barControls)
            case .finishing:
                RecorderPhaseProgressView(
                    title: model.recorderTransitionStage.title,
                    accessibilityIdentifier: RecorderAccessibilityID.phaseFinishing, finishing: true
                )
            case .editor, .recordingComplete:
                // The panel is already ordered out for this phase; a compact
                // root remains only to keep the generic host type stable.
                RecorderPhaseProgressView(
                    title: appLocalized("正在打开编辑器…"),
                    accessibilityIdentifier: "recorder.phase.editor-transition"
                )
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .recorderSurface(radius: RecorderStyle.islandRadius)
        .contentShape(RecorderStyle.shell(radius: RecorderStyle.islandRadius))
        .modifier(RecorderSystemWindowDragModifier())
        .onPreferenceChange(RecorderBarSize.self) { [onWindowLayoutChange] size in
            Task { @MainActor in onWindowLayoutChange(size) }
        }
        .font(.appUI(.body))
        .appControlFocusAppearance()
    }
}

private struct RecorderSystemWindowDragModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.gesture(WindowDragGesture())
        } else {
            content
        }
    }
}

struct RecorderPhaseProgressView: View {
    let title: String
    let accessibilityIdentifier: String
    var finishing = false

    var body: some View {
        HStack(spacing: 10) {
            RecorderTakeIndicator(state: finishing ? .finishing : .preparing)
            Text(title).font(.appUI(size: 13, weight: .medium))
                .fixedSize(horizontal: true, vertical: false)
                .contentTransition(.opacity)
        }
        .foregroundStyle(EditorTheme.primaryText)
        .padding(.horizontal, 20)
        .frame(height: 44)
        .recorderSegment()
        .transition(.barControls)
        .animation(RecorderMotion.fade, value: title)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// Holds one immutable editor generation. Opening another project recreates
/// the editor window and therefore constructs a fresh context atomically.
private struct EditorSessionHost: View {
    let model: AppModel
    @StateObject private var contextProvider: EditorSessionContextProvider

    init(model: AppModel) {
        self.model = model
        _contextProvider = StateObject(
            wrappedValue: EditorSessionContextProvider(model: model)
        )
    }

    var body: some View {
        Group {
            if model.project.awaitingFirstImport {
                ProjectImportStage(model: model)
            } else {
                EditorView(context: contextProvider.context)
            }
        }
        .id(contextProvider.context.id)
        .appControlFocusAppearance()
        // NSWindow owns appearance so native and SwiftUI chrome change in
        // the same transition, before either tree redraws in the new theme.
    }
}

@MainActor
enum WindowCoordinator {
    static func isOnWelcomePage(_ source: AppModel) -> Bool {
        source === model && permissionWindowController?.isOnWelcomePage == true
    }

    static let recorderControl = EditorRecorderControl()
    private static var hidesRecorderBesideEditor = false

    static func toggleRecorder(from window: NSWindow?) {
        guard let window, editorWindowController.owns(window), !AppDialogPresenter.isPresenting,
              let editor = activeEditorModel, let recorder = model else { return }
        if editor === recorder {
            // Split only on the first request. The existing editor window,
            // document, undo stack, playhead and media graph stay in place.
            guard recordingProjectEditor.adopt(editor) else { return }
            let next = AppModel(playheadHistory: editor.playheadHistory, recordingSetup: editor.configuration)
            next.refreshCaptureReadiness()
            install(model: next)
            apply(phase: next.phase, model: next)
            return
        }
        if permissionWindowController?.isManualGuideActive == true {
            permissionWindowController?.bringToFront()
        } else if let cameraStudio {
            cameraStudio.window?.makeKeyAndOrderFront(nil)
        } else if recorder.phase == .recordingComplete {
            completionWindowController.bringToFront()
        } else if recorder.phase != .setup {
            recorderPanelController?.bringToFront()
        } else if hidesRecorderBesideEditor {
            hidesRecorderBesideEditor = false
            recorder.refreshCaptureReadiness()
            apply(phase: recorder.phase, model: recorder)
        } else {
            hideRecorderBesideEditor()
        }
    }

    @discardableResult
    static func hideRecorderBesideEditor() -> Bool {
        guard let model, model.phase == .setup, !hidesRecorderBesideEditor,
              recordingProjectEditor.presentedModel != nil, !model.cameraStudioIsPresented,
              !model.captureSetup.isPresentingSelection, !AppDialogPresenter.isPresenting,
              permissionWindowController?.isManualGuideActive != true else { return false }
        hidesRecorderBesideEditor = true
        model.cancelPendingRecordingRestart()
        RecorderPopoverPresenter.shared.dismiss()
        RecorderMemoController.shared.suspend()
        model.deferredInputResume = true
        model.suspendLiveInputIndicators()
        apply(phase: model.phase, model: model)
        editorWindowController.bringToFront()
        return true
    }

    static func showRecorderHome(returningFrom editor: AppModel? = nil) {
        guard let model, editor == nil || editor === model ||
                (editor === recordingProjectEditor.model && hidesRecorderBesideEditor),
              model.phase == .setup, !model.cameraStudioIsPresented,
              let permissionWindowController else { return }
        RecorderPopoverPresenter.shared.dismiss()
        // Reduced motion and native full screen skip the normal dissolve.
        if editor != nil { editorWindowController.closeForPhaseChange() }
        RecorderMemoController.shared.suspend()
        recorderPanelController?.hide()
        permissionWindowController.presentManually(.home)
    }

    static func showWelcomeOpenError(_ message: String, url: URL, for source: AppModel) -> Bool {
        guard source === model else { return false }
        return permissionWindowController?.reportOpeningError(for: url, message: message) == true
    }

    static func showFirstLaunchGuide() { presentReview(.guide) }

    /// Preview the same film and welcome window without restarting the lessons.
    static func replayOpening() { presentReview(.opening) }

    private static func presentReview(_ destination: RequiredPermissionWindowController.Visit) {
        guard FirstLaunchGuideAccess.shared.isAvailable,
              let permissionWindowController else { return }
        AppSettingsWindowController.shared.hideForFirstLaunchGuide()
        RecorderPopoverPresenter.shared.dismiss()
        RecorderMemoController.shared.suspend()
        recorderPanelController?.hide()
        permissionWindowController.presentManually(destination)
    }

    static func resumeWorkspaceAfterPermissionGuide(replay: Bool) {
        guard let model else { return }
        if model.phase == .setup, model.deferredInputResume, !hidesRecorderBesideEditor {
            model.resumeLiveInputIndicatorsForSetup()
        }
        if replay {
            FirstUseTourController.controller(for: .recorder).prepareReplay()
            FirstUseTourController.controller(for: .editor).prepareReplay()
        }
        apply(phase: model.phase, model: model)
        bringCurrentWindowFront()
        let kind: FirstUseTourKind = model.phase == .editor || hidesRecorderBesideEditor ? .editor : .recorder
        FirstUseTourController.controller(for: kind).resume()
    }

    private static let editorWindowController = EditorWindowController()
    private static let recordingProjectEditor = RecordingProjectEditor()
    private static var cameraStudio: CameraStudioWindowController?
    private static let completionWindowController = RecordingCompletionWindowController()
    private static var recorderPanelController: RecorderPanelController?
    private static var permissionWindowController: RequiredPermissionWindowController?
    private static var presentationObservation: AnyCancellable?
    private static var model: AppModel?
    static var recorderModel: AppModel? { model }
    static var isRecorderVisible: Bool {
        guard let panel = recorderPanelController?.window else { return false }
        return panel.isVisible && panel.isOnActiveSpace && !panel.isMiniaturized && panel.alphaValue > 0
    }

    /// Unlike the editor's toggle, an automation retry must never hide the bar.
    static func presentRecorderForAssistant() {
        NSApp.activate(ignoringOtherApps: true)
        ProjectLibraryWindow.shared.dismissForRecording()
        guard !ProjectLibraryWindow.shared.visible else { return }
        if let model, model.phase == .setup, permissionWindowController?.isOnWelcomePage == true {
            permissionWindowController?.dismissHomeForRecording()
            if permissionWindowController?.isManualGuideActive == true || model.showsRequiredPermissionGate {
                permissionWindowController?.bringToFront()
                return
            }
            apply(phase: .setup, model: model)
        }
        if !isRecorderVisible, let editor = activeEditorModel,
           editor === model || hidesRecorderBesideEditor,
           let window = NSApp.windows.first(where: { editorWindowController.owns($0) }) {
            toggleRecorder(from: window)
        } else if isRecorderVisible {
            recorderPanelController?.bringToFront()
        } else {
            bringCurrentWindowFront()
        }
    }
    private static var recordingMarkerHotKey: RecordingMarkerHotKey?
    /// A project opened by Finder or the Dock recent-items menu should appear
    /// on the system main display. AppKit's global frame autosave otherwise
    /// restores the last editor display for every project, which makes a cold
    /// right-click open look permanently pinned to a secondary monitor.
    private static var pendingExternalProjectVisibleFrame: NSRect?

    static func install(model: AppModel) {
        presentationObservation = nil
        recordingMarkerHotKey?.invalidate()
        permissionWindowController?.shutdown()
        recorderPanelController?.shutdown()
        hidesRecorderBesideEditor = false
        self.model = model
        recordingMarkerHotKey = RecordingMarkerHotKey(model: model)
        recordingProjectEditor.onPresentationChange = { [weak model] in
            guard let model, self.model === model else { return }
            apply(phase: model.phase, model: model)
        }
        recordingProjectEditor.onFailure = { [weak model] message in
            model?.errorMessage = message
        }
        recorderPanelController = RecorderPanelController(model: model)
        permissionWindowController = RequiredPermissionWindowController(model: model)
        let presentationTriggers: [AnyPublisher<Void, Never>] = [
            model.$cameraStudioIsPresented.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$phase.map { _ in () }.eraseToAnyPublisher(),
            model.$hasVerifiedScreenRecordingPermission
                .map { _ in () }.eraseToAnyPublisher(),
            model.$hasAccessibilityPermission
                .map { _ in () }.eraseToAnyPublisher(),
            model.$hasCompletedRequiredPermissionOnboarding
                .map { _ in () }.eraseToAnyPublisher(),
            model.captureSetup.$readiness
                .map { _ in () }.eraseToAnyPublisher(),
        ]
        presentationObservation = Publishers.MergeMany(presentationTriggers)
            // `@Published` emits from willSet. Reading the model directly in
            // that synchronous callback leaves every window one state behind:
            // the permission button waits for the next poll and a cold-opened
            // project remains on the finishing surface. Deliver on the next
            // main-queue turn so all related properties hold their new values.
            .receive(on: DispatchQueue.main)
            .sink { [weak model] in
                guard let model, self.model === model else { return }
                apply(phase: model.phase, model: model)
            }
    }

    private static func apply(phase: AppPhase, model: AppModel) {
        if !hasRecordingProjectEditor || phase != .setup { hidesRecorderBesideEditor = false }
        updateRecorderControl()
        if model.showsRequiredPermissionGate || (phase != .setup && phase != .preparing && phase != .recording) {
            RecorderMemoController.shared.suspend()
        }
        let guideAvailable = phase == .setup || phase == .editor
        if FirstLaunchGuideAccess.shared.isAvailable != guideAvailable {
            FirstLaunchGuideAccess.shared.isAvailable = guideAvailable
        }
        guard let recorderPanelController,
              let permissionWindowController else { return }
        permissionWindowController.refreshDragAssistantState()
        if phase == .finishing, model.recorderTransitionStage == .openingEditor,
           permissionWindowController.isVisible {
            permissionWindowController.setOpeningProject(true)
            return
        }
        if phase != .editor { permissionWindowController.setOpeningProject(false) }
        if phase == .finishing, editorWindowController.isDeparting { return }
        // Readiness changes during a manual review must not bring the existing
        // floating recorder/editor back above the unfinished permission page.
        if permissionWindowController.isManualGuideActive,
           phase == .setup || phase == .editor { return }
        if phase != .setup {
            recorderPanelController.setCaptureSelectionActive(false, restoringSetup: false)
        }
        if phase != .recordingComplete {
            completionWindowController.close(openingEditor: phase == .editor && model.recorderTransitionStage == .openingEditor)
        }
        if model.cameraStudioIsPresented, phase == .recordingComplete || phase == .editor {
            model.leaveCameraStudio()
        }
        if !model.cameraStudioIsPresented, let controller = cameraStudio {
            cameraStudio = nil
            controller.close()
        }
        if let editor = recordingProjectEditor.presentedModel {
            // Recorder notifications must not steal focus from a recording
            // or force a still-valid editor to recreate its playback graph.
            if !editorWindowController.isShowing(model: editor) {
                showEditor(model: editor)
            }
        } else if phase == .editor {
            // Permission/readiness refreshes also arrive after app activation.
            // Updating an already-present editor must not reorder it above an
            // explicitly requested Settings window. Dock/Finder requests keep
            // their separate bringToFront / preferred-display paths.
            if !editorWindowController.isShowing(model: model) || pendingExternalProjectVisibleFrame != nil {
                showEditor(model: model)
            }
        } else if !editorWindowController.isDeparting {
            editorWindowController.closeForPhaseChange()
        }
        // Readiness, permission polls and app activation can all re-enter
        // apply. A deliberate hide lasts until an explicit show or editor close.
        if phase == .setup && ProjectLibraryWindow.shared.visible {
            RecorderMemoController.shared.suspend()
            recorderPanelController.hide()
            return
        }
        if hidesRecorderBesideEditor {
            recorderPanelController.hide()
            permissionWindowController.hide()
            return
        }
        if model.showsRequiredPermissionGate {
            completionWindowController.close()
            recorderPanelController.hide()
            permissionWindowController.present()
            return
        }

        if phase == .setup, model.deferredInputResume { model.resumeLiveInputIndicatorsForSetup() }
        if phase != .editor { permissionWindowController.hide() }
        if phase == .editor { permissionWindowController.hide(animated: true) }
        if model.cameraStudioIsPresented {
            if cameraStudio == nil {
                let controller = CameraStudioWindowController(model: model, screen: recorderPanelController.window.screen)
                cameraStudio = controller
                RecorderMemoController.shared.suspend()
                recorderPanelController.hide()
                controller.showWindow(nil)
                controller.window?.makeKeyAndOrderFront(nil)
            }
            return
        }
        switch phase {
        case .recordingComplete:
            let capturedScreen = NSScreen.screens.first { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? NSNumber)?.uint32Value == model.project.capture.displayID
            }
            let preferredScreen = capturedScreen ?? recorderPanelController.window.screen
            recorderPanelController.present(phase: phase)
            completionWindowController.show(model: model, preferredScreen: preferredScreen)
        case .editor:
            recorderPanelController.present(phase: phase)
        case .setup, .preparing, .recording, .finishing:
            recorderPanelController.present(phase: phase)
        }
        RecorderMemoController.shared.resumeAfterPhaseChange(
            phase, isSelectingSource: model.captureSetup.isPresentingSelection,
            relativeTo: recorderPanelController.window
        )
    }

    private static func showEditor(model: AppModel) {
        let preferredVisibleFrame = pendingExternalProjectVisibleFrame
        pendingExternalProjectVisibleFrame = nil
        editorWindowController.show(model: model, preferredVisibleFrame: preferredVisibleFrame)
    }

    static var activeEditorModel: AppModel? {
        recordingProjectEditor.presentedModel ?? (model?.phase == .editor ? model : nil)
    }

    static var captureNeedsPriority: Bool {
        guard let model else { return false }
        return model.phase == .preparing || model.phase == .recording || model.phase == .finishing
            || model.cameraStudioIsPresented
    }

    static var updateRequiresWaiting: Bool {
        projectChangeRequiresWaiting || AgentProjectCommands.shared.switching
    }

    static var projectChangeRequiresWaiting: Bool {
        if AgentProjectCommands.shared.terminating || AgentBridgeServer.shared.hasActiveRequests { return true }
        if AppDialogPresenter.isPresenting || captureNeedsPriority || model?.phase == .recordingComplete ||
            model?.isResolvingCompletedRecording == true { return true }
        for session in [model, recordingProjectEditor.model].compactMap({ $0 }) {
            if session.phase == .finishing || session.projectTransitionInProgress || session.editorMediaIsBusy { return true }
        }
        return model != nil && AgentChatModel.shared.isRunning
    }

    static var hasRecordingProjectEditor: Bool { recordingProjectEditor.model != nil }

    private static func updateRecorderControl() {
        guard let model else { return }
        recorderControl.update(recorder: model, besideEditor: hasRecordingProjectEditor,
                               hidden: hidesRecorderBesideEditor)
    }

    /// Start the visual exit only after all user decisions. Saving runs
    /// concurrently; a failed save returns to the same editable session.
    static func leaveEditor(for model: AppModel) -> WindowDissolve? {
        editorWindowController.beginDeparture(for: model)
    }

    /// All URL entrances share this routing, including Dock, Finder and the
    /// editor's own picker. A live take is never replaced by an editing file.
    static func routeProjectOpen(at url: URL, from requester: AppModel) -> Bool {
        if requester.hasOpenProject(at: url) {
            if requester === activeEditorModel { editorWindowController.bringToFront() }
            return true
        }
        guard let recorder = model else { return false }
        let packageURL = url.lastPathComponent == "project.json" ? url.deletingLastPathComponent() : url
        let recorderOwnsPendingTake = recorder.phase == .preparing || recorder.phase == .recording
            || recorder.phase == .recordingComplete
            || (recorder.phase == .finishing && recorder.recordingRuns.active != nil)
        // This guard also covers the independent editor's own picker. A
        // shared URL must never activate a second persistence epoch for a take
        // whose writer or completion decision is still owned by the recorder.
        if recorderOwnsPendingTake, let currentURL = recorder.currentSession?.packageURL,
           currentURL.standardizedFileURL.resolvingSymlinksInPath().path
            == packageURL.standardizedFileURL.resolvingSymlinksInPath().path {
            requester.errorMessage = "这次录制尚未进入编辑器，请先完成录制后的处理。"
            return true
        }
        guard requester === recorder else { return false }
        let separateEditorIsRequired = recorder.cameraStudioIsPresented || hasRecordingProjectEditor
            || recorderOwnsPendingTake
        guard separateEditorIsRequired else { return false }
        if permissionWindowController?.isManualGuideActive == true {
            permissionWindowController?.dismissForProject()
            apply(phase: recorder.phase, model: recorder)
        }
        // Going back to the project that is already open must preserve its
        // playhead, undo history and any export in flight.
        if recordingProjectEditor.presentedModel?.hasOpenProject(at: packageURL) == true {
            editorWindowController.bringToFront()
            return true
        }
        recordingProjectEditor.openProject(at: packageURL, playheadHistory: recorder.playheadHistory)
        return true
    }

    static func closeRecordingProjectEditorForReplacement() async -> Bool {
        await recordingProjectEditor.closeForReplacement()
    }

    static func flushEditorsForTermination() async -> Bool {
        if let model, model.phase == .editor, !(await model.flushEditorForTermination()) {
            return false
        }
        return await recordingProjectEditor.flushForTermination()
    }

    static func beginCaptureSourceSelection(source: RecorderSourceMode) {
        updateRecorderControl()
        RecorderMemoController.shared.suspend()
        recorderPanelController?.setCaptureSelectionActive(true, source: source)
    }

    static func endCaptureSourceSelection(restoringRecorder: Bool = true) {
        updateRecorderControl()
        // Selection cleanup also runs during permission onboarding. Never
        // restore the recorder or memo before the permission page hands off.
        let shouldRestoreRecorder = restoringRecorder && !hidesRecorderBesideEditor
            && model?.phase == .setup && model?.cameraStudioIsPresented != true
            && model?.showsRequiredPermissionGate == false
            && permissionWindowController?.isManualGuideActive != true
        recorderPanelController?.setCaptureSelectionActive(
            false,
            restoringSetup: shouldRestoreRecorder
        )
        guard shouldRestoreRecorder else { return }
        if let owner = recorderPanelController?.window {
            RecorderMemoController.shared.restoreIfNeeded(relativeTo: owner)
        }
    }

    static func restoreCaptureSourceSelectionFocus() {
        guard let model, model.phase == .setup, !hidesRecorderBesideEditor,
              !model.showsRequiredPermissionGate,
              permissionWindowController?.isManualGuideActive != true else { return }
        endCaptureSourceSelection()
        guard let window = recorderPanelController?.window, window.isVisible else { return }
        if window.canBecomeMain { NSApplication.shared.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
    }

    static func toggleRecorderMemo() {
        guard let model, !hidesRecorderBesideEditor, model.phase == .setup || model.phase == .recording,
              let owner = recorderPanelController?.window else { return }
        RecorderMemoController.shared.toggle(relativeTo: owner)
    }

    static func recorderDisplayID() -> UInt32? {
        guard let window = recorderPanelController?.window else { return nil }
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? window.screen
        return (screen?.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber)?.uint32Value
    }

    static func libraryVisibilityChanged() {
        guard let model, model.phase == .setup else { return }
        apply(phase: model.phase, model: model)
    }

    static func bringCurrentWindowFront() {
        if ProjectLibraryWindow.shared.visible { ProjectLibraryWindow.shared.show(); return }
        if permissionWindowController?.isManualGuideActive == true {
            permissionWindowController?.bringToFront()
        } else if let cameraStudio {
            cameraStudio.window?.makeKeyAndOrderFront(nil)
        } else if model?.phase == .recordingComplete {
            completionWindowController.bringToFront()
        } else if activeEditorModel != nil {
            editorWindowController.bringToFront()
        } else if model?.showsRequiredPermissionGate == true {
            permissionWindowController?.bringToFront()
        } else {
            recorderPanelController?.bringToFront()
        }
    }

    static func prepareExternalProjectPresentation() {
        guard let visibleFrame = (activeCursorScreen() ?? systemMainScreen())?.visibleFrame else { return }
        if editorWindowController.moveVisibleWindow(to: visibleFrame) {
            pendingExternalProjectVisibleFrame = nil
        } else {
            pendingExternalProjectVisibleFrame = visibleFrame
        }
    }

    private static func activeCursorScreen() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }

    private static func systemMainScreen() -> NSScreen? {
        let displayID = UInt32(CGMainDisplayID())
        return NSScreen.screens.first { screen in
            (screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber)?.uint32Value == displayID
        } ?? NSScreen.screens.first
    }

    static func showPermissionDragAssistant(
        for permission: RequiredRecordingPermissionKind
    ) {
        permissionWindowController?.showDragAssistant(for: permission)
    }

    static func dismissPermissionDragAssistant() {
        permissionWindowController?.refreshDragAssistantState()
    }

    /// Menu-bar "打开项目…" entry. A recorder/editor has one authoritative
    /// current project; replacing it first crosses AppModel's save barrier.
    static func openProjectFromMenu() {
        if ProjectLibraryWindow.shared.visible { ProjectLibraryWindow.shared.pick(); return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        model?.openProjectPicker()
    }

    static func refreshRecordingSurfaceDefaults() {
        guard let model, model.phase == .setup else { return }
        model.applyRecordingSurfaceDefaults()
    }

    static func setDefaultSystemAudioRecordingEnabled(_ enabled: Bool) {
        if let model {
            model.setDefaultSystemAudioRecordingEnabled(enabled)
        } else {
            UserDefaults.standard.set(
                enabled,
                forKey: CaptureDevicePreferenceKey.systemAudioEnabled
            )
        }
    }

    static func setDefaultMicrophoneRecordingEnabled(_ enabled: Bool) {
        if let model {
            model.setDefaultMicrophoneRecordingEnabled(enabled)
        } else {
            UserDefaults.standard.set(
                enabled,
                forKey: CaptureDevicePreferenceKey.microphoneEnabled
            )
        }
    }

    static func shutdown() {
        RecorderMemoController.shared.shutdown()
        presentationObservation = nil
        recordingMarkerHotKey?.invalidate()
        recordingMarkerHotKey = nil
        cameraStudio?.close()
        cameraStudio = nil
        completionWindowController.close()
        editorWindowController.closeForPhaseChange()
        recordingProjectEditor.shutdown()
        permissionWindowController?.shutdown()
        permissionWindowController = nil
        recorderPanelController?.shutdown()
        recorderPanelController = nil
        model?.shutdownForApplicationTermination()
        model = nil
    }
}

/// Owns one editor session at a time. Closing its traffic-light button asks the
/// model to close the project; the model's phase transition then tears down this
/// window and restores the previous surface. Returning `false` from the delegate is
/// important because the close request may be cancelled by the save alert.
@MainActor
private final class EditorWindowController: NSObject, NSWindowDelegate {
    private let opacity = WindowDissolve()
    var isDeparting: Bool { opacity.isLeaving }

    func beginDeparture(for model: AppModel) -> WindowDissolve? {
        guard self.model === model, let window = windowController?.window, window.isVisible,
              !window.styleMask.contains(.fullScreen), !window.isMiniaturized, !SpringMotion.reducesMotion
        else { return nil }
        FirstUseTourController.controller(for: .editor).suspend()
        removeFirstMouseActivationMonitor()
        // The save barrier has begun. Neither a pointer nor a key event can
        // edit the retiring document while its last live frame dissolves.
        window.ignoresMouseEvents = true
        window.identifier = .init("dogsc.editor.retiring")
        window.resignKey()
        opacity.run(window, .leave) { [weak self] in
            self?.closeForPhaseChange()
        }
        return opacity
    }

    private weak var model: AppModel?
    private var windowController: NSWindowController?
    /// Keep the type-erased hosting view so phase teardown can replace its
    /// root before AppKit detaches the window. Removing the content
    /// view on its own does not synchronously dismantle a
    /// SwiftUI graph; its local event monitors can otherwise keep the entire
    /// editor generation (players and Core Image surfaces included) alive in
    /// the recorder phase.
    private var hostingView: EditorFirstMouseHostingView<AnyView>?
    private var firstMouseActivationMonitor: Any?
    private var framePersistTask: Task<Void, Never>?
    private var isClosingForPhaseChange = false
    private var isRequestingProjectClose = false

    /// Finder/Dock project opens target the active screen under the cursor.
    /// Preserve the user's filled state across displays of different sizes.
    func moveVisibleWindow(to visibleFrame: NSRect) -> Bool {
        guard let window = windowController?.window else { return false }
        let currentlyFilled = window.screen.map {
            EditorWindowTitlebarDoubleClickAction.isFrameFilled(window.frame, in: $0.visibleFrame)
        } ?? false
        let target = (currentlyFilled || AppPreferences.editorWindowPrefersFilled)
            ? visibleFrame
            : centeredFrame(preserving: window.frame, inside: visibleFrame)
        window.setFrame(target, display: true)
        return true
    }

    func show(model: AppModel, preferredVisibleFrame: NSRect? = nil) {
        if self.model !== model || isDeparting { closeForPhaseChange() }
        self.model = model

        if let window = windowController?.window {
            NSApplication.shared.activate(ignoringOtherApps: true)
            if let preferredVisibleFrame {
                let currentlyFilled = window.screen.map {
                    EditorWindowTitlebarDoubleClickAction.isFrameFilled(window.frame, in: $0.visibleFrame)
                } ?? false
                let target = (currentlyFilled || AppPreferences.editorWindowPrefersFilled)
                    ? preferredVisibleFrame
                    : centeredFrame(preserving: window.frame, inside: preferredVisibleFrame)
                window.setFrame(target, display: true)
            }
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            CaptureEditorWindows.shared.register(window)
            return
        }

        let hostingView = EditorFirstMouseHostingView(
            rootView: AnyView(EditorSessionHost(model: model))
        )
        // The window owns its frame and minimum size. Content fitting must
        // not replace the display-sized initial frame during attachment.
        hostingView.sizingOptions = []
        self.hostingView = hostingView
        let targetVisibleFrame = preferredVisibleFrame
            ?? activeCursorScreen()?.visibleFrame
            ?? systemMainScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1728, height: 900)
        let styleMask: NSWindow.StyleMask = [
            .titled,
            .closable,
            .miniaturizable,
            .resizable,
            .fullSizeContentView,
        ]
        let window = EditorWorkspaceWindow(
            contentRect: NSWindow.contentRect(
                forFrameRect: targetVisibleFrame,
                styleMask: styleMask
            ),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.identifier = recorderEditorWindowIdentifier
        window.hideStandardControls()
        window.title = "\(AppIdentity.displayName) \(appLocalized("编辑器"))"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = AppPreferences.appearancePreference.appKitAppearance
        window.backgroundColor = SkyInk.page
        window.hasShadow = true
        window.animationBehavior = .none
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.tabbingMode = .disallowed
        window.sharingType = .readOnly
        window.collectionBehavior = [.managed]
        window.contentMinSize = editorMinimumSize()
        window.delegate = self
        let firstVisit = FirstUseTourController.controller(for: .editor).isPending
        if AppPreferences.editorWindowPrefersFilled || firstVisit {
            // Fill the target display's work area cleanly, even if the last
            // session ran on a smaller or larger monitor.
            window.setFrame(targetVisibleFrame, display: false)
        } else {
            let restoredFrame = window.setFrameUsingName(
                AppPreferences.editorWindowFrameAutosaveName
            )
            if !restoredFrame {
                window.setFrame(targetVisibleFrame, display: false)
            } else if let preferredVisibleFrame {
                window.setFrame(
                    centeredFrame(
                        preserving: window.frame,
                        inside: preferredVisibleFrame
                    ),
                    display: false
                )
            }
        }
        // Restore the frame before mounting the editor. Attaching to a
        // second, provisional size builds a throwaway timeline and document
        // layout, and can expose collapsed sidebars to the first lesson.
        hostingView.frame = NSRect(origin: .zero, size: window.contentView?.bounds.size ?? window.frame.size)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        let controller = NSWindowController(window: window)
        windowController = controller
        installFirstMouseActivationMonitor(for: window)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let restoresSpace = !firstVisit && UserDefaults.standard.bool(forKey: AppPreferences.editorWindowFullScreenKey)
        opacity.run(window, .enter, animated: !restoresSpace) { [weak window] in
            window?.finishPresenting()
            FirstUseTourController.controller(for: .editor).resume()
        }
        CaptureEditorWindows.shared.register(window)
        // 不把键盘焦点交给第一个可聚焦控件（导出按钮等），避免无边框
        // 窗口出现"键盘控制"焦点环；与录制条面板同一先例。
        window.makeFirstResponder(nil)
        if restoresSpace {
            DispatchQueue.main.async { [weak window] in
                guard let window,
                      !window.styleMask.contains(.fullScreen) else { return }
                window.toggleFullScreen(nil)
            }
        }
    }

    func closeForPhaseChange() {
        opacity.cancel()
        guard let controller = windowController else { return }
        removeFirstMouseActivationMonitor()
        isClosingForPhaseChange = true
        // Force SwiftUI's disappearance hooks while the host still has a live
        // window. They own the editor's keyboard/mouse monitors and explicit
        // player/preview invalidation; relying on AppKit's later controller
        // release left those hooks deferred indefinitely.
        hostingView?.rootView = AnyView(EmptyView())
        hostingView?.layoutSubtreeIfNeeded()
        if let window = controller.window {
            persistWindowFrameState(window)
            CaptureEditorWindows.shared.unregister(window)
            window.delegate = nil
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        hostingView = nil
        windowController = nil
        model = nil
        isRequestingProjectClose = false
        isClosingForPhaseChange = false
    }

    func isShowing(model: AppModel) -> Bool {
        windowController != nil && self.model === model && !isDeparting
    }

    func owns(_ window: NSWindow) -> Bool {
        windowController?.window === window && !isDeparting && !isRequestingProjectClose
    }

    func bringToFront() {
        guard let window = windowController?.window else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// SwiftUI controls normally consume the first click only to reactivate an
    /// inactive AppKit window. A notification can therefore leave the timeline
    /// looking active while its first click does nothing. Make this editor key
    /// in the local-event preflight and return the same event so the intended
    /// timeline button/drag also executes on that click.
    private func installFirstMouseActivationMonitor(for editorWindow: NSWindow) {
        removeFirstMouseActivationMonitor()
        firstMouseActivationMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self, weak editorWindow] event in
            guard self != nil,
                  let editorWindow,
                  event.window === editorWindow else { return event }
            if !NSApplication.shared.isActive || !editorWindow.isKeyWindow {
                NSApplication.shared.activate(ignoringOtherApps: true)
                editorWindow.makeKey()
            }

            // `.fullSizeContentView` leaves a thin native title-bar band above
            // the custom SwiftUI toolbar on some MacBook layouts. The toolbar's
            // backmost interaction view cannot cover that separate AppKit
            // region, so handle its blank area at the owning window boundary.
            // Standard traffic-light buttons are explicitly excluded.
            if event.type == .leftMouseDown,
               event.clickCount == 2,
               self?.isBlankNativeTitlebarHit(
                   event.locationInWindow,
                   in: editorWindow
               ) == true {
                EditorWindowTitlebarDoubleClickAction.perform(on: editorWindow)
                return nil
            }
            return event
        }
    }

    private func isBlankNativeTitlebarHit(
        _ location: NSPoint,
        in window: NSWindow
    ) -> Bool {
        // contentLayoutRect excludes AppKit's native title-bar safe area even
        // when the content view itself extends beneath that area.
        guard location.y >= window.contentLayoutRect.maxY else { return false }
        // A hosting-view hit belongs to a SwiftUI control (e.g. settings).
        // Empty chrome already receives mouseDown in EditorWindowChromeView.
        if let content = window.contentView, let parent = content.superview,
           let hit = parent.hitTest(parent.convert(location, from: nil)),
           hit === content || hit.isDescendant(of: content) { return false }

        return true
    }

    private func removeFirstMouseActivationMonitor() {
        guard let firstMouseActivationMonitor else { return }
        NSEvent.removeMonitor(firstMouseActivationMonitor)
        self.firstMouseActivationMonitor = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isClosingForPhaseChange else { return true }
        requestClose(sender)
        return false
    }

    private func requestClose(_ sender: NSWindow) {
        guard sender === windowController?.window, !isRequestingProjectClose, !isClosingForPhaseChange else { return }
        persistWindowFrameState(sender)
        isRequestingProjectClose = true
        // Run after AppKit finishes the current close dispatch. A successful
        // request changes the phase and closes this window through the method
        // above; cancelling the alert leaves the editor exactly as it was.
        Task { @MainActor [weak self, weak sender] in
            guard let self, let sender, sender === self.windowController?.window else { return }
            self.model?.requestCloseProject()
            if self.model?.phase == .editor {
                self.isRequestingProjectClose = false
            }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let window = windowController?.window { CaptureEditorWindows.shared.register(window) }
        UserDefaults.standard.set(
            true,
            forKey: AppPreferences.editorWindowFullScreenKey
        )
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window = windowController?.window { CaptureEditorWindows.shared.register(window) }
        UserDefaults.standard.set(
            false,
            forKey: AppPreferences.editorWindowFullScreenKey
        )
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let window = notification.object as? NSWindow {
            framePersistTask?.cancel()
            persistWindowFrameState(window)
        }
    }

    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              !window.inLiveResize,
              EditorWindowZoomState.activeTargetFrame(for: window) == nil else { return }
        // Debounce UserDefaults frame writes while dragging the window across displays.
        framePersistTask?.cancel()
        framePersistTask = Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, let window else { return }
            self.persistWindowFrameState(window)
        }
    }

    private func persistWindowFrameState(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
              let screen = window.screen else { return }
        let filled = EditorWindowTitlebarDoubleClickAction.isFrameFilled(
            window.frame,
            in: screen.visibleFrame
        )
        AppPreferences.editorWindowPrefersFilled = filled
        if !filled {
            EditorWindowZoomState.rememberNonFilledFrame(window.frame, for: window)
            window.saveFrame(usingName: AppPreferences.editorWindowFrameAutosaveName)
        }
    }

    private func activeCursorScreen() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }

    private func editorMinimumSize() -> NSSize {
        // Match SwiftUI's content minimum on every display. A window created
        // on a large monitor must still fit when moved to a small one.
        EditorWorkspaceLayout.minimumWindowSize
    }

    private func centeredFrame(
        preserving frame: NSRect,
        inside visibleFrame: NSRect
    ) -> NSRect {
        let size = NSSize(
            width: min(frame.width, visibleFrame.width),
            height: min(frame.height, visibleFrame.height)
        )
        return NSRect(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        ).integral
    }

    private func systemMainScreen() -> NSScreen? {
        let displayID = UInt32(CGMainDisplayID())
        return NSScreen.screens.first { screen in
            (screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber)?.uint32Value == displayID
        } ?? NSScreen.screens.first
    }
}
