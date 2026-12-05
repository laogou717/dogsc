import AppKit
import AVKit
import Combine
import QuartzCore
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers


struct EditorView: View {
    let context: EditorSessionContext
    @ObservedObject var hostActions: EditorHostActions
    /// `ExportSheet` observes `exporter` directly; observing it on the root
    /// `EditorView` would rebuild the entire studio 15×/s behind the sheet.
    let exporter: VideoExporter
    @StateObject var editorStore: EditorStore
    @State var mediaSession: EditorMediaSession
    @State var playbackController: EditorPlaybackController
    /// The bin's preview takes over the monitor, so the stage observes it:
    /// previewing swaps the progress row and the canvas bar for the file's.
    @ObservedObject var assetMonitor = EditorAssetMonitor.shared
    @Environment(\.undoManager) var undoManager
    @State var cropSourceID: UUID?
    @State var pendingRecordingImport: RecordingImportBatch?
    @State var recordingImportTime: TimeInterval?
    @State var queuedRecordingImports: [([URL], TimeInterval?)] = []
    @State var recordingImportTask: Task<Void, Never>?
    @State var showsExportSheet = false
    @State var exportScope: EditorExportScope = .fullProject
    @State var showsShortcutCheatsheet = false
    /// UndoManager's flags are not observable; mirror them from its notices.
    @State var canUndo = false
    @State var canRedo = false
    /// A short "Undo: Adjust Zoom" chip, so ⌘Z is never a silent jump.
    @State var undoToast: EditorUndoToast?
    @State var showsScenePresetPopover = false
    @State var savedStylePresets: [EditorStylePreset] = []
    @State var isNamingStylePreset = false
    @State var stylePresetName = ""
    @State var activeStylePresetID: UUID?
    @State var activeStyleSnapshot: EditorStylePreset?
    @State var activeStylePresetBackgroundSources: [BackgroundSource] = []
    @State var updatingStylePresetID: UUID?
    @State var defaultStylePresetID: UUID?
    @State var stylePresetTask: Task<Void, Never>?
    @State var isSavingStylePreset = false
    @State var stylePresetError: String?
    @State var stylePresetAppliedNotice: String?
    @State var stylePresetAppliedRevision: UInt64?
    @State var stylePresetNotice: String?
    @State var pendingStylePreset: EditorStylePreset?
    @State var scenePresetSelectedIDs: Set<UUID> = []
    @State var scenePresetAppliesToAll = false
    @State var spaceKeyMonitor: Any?
    @State var titleEditingMouseMonitor: Any?
    @State var titleInputRegion = EditorTextInputRegion()
    @State var isEditingTitle = false
    @State var titleDraft = ""
    /// Sync repair is an exceptional workflow, not a permanent editor lane.
    /// The camera inspector owns its disclosure while the timeline mirrors it.
    @State var isCameraSyncEditing = false
    @State var explicitInspectorTab: InspectorTab?
    /// The 全片设置 page currently pushed in the inspector (nil = overview).
    @State var inspectorSettingsPage: EditorSettingsPage?
    @State var showsQuickPrompt = false
    @State var inspectorMovesDown = true
    @State var timelineTrackVisibility: EditorTimelineTrackVisibility
    @AppStorage(AppPreferences.audioLoudnessNormalizationEnabledKey)
    var normalizesAudioLoudness = true
    @AppStorage(AppPreferences.previewResolutionModeKey)
    var previewResolutionMode = EditorPreviewResolutionMode.defaultValue
    @State var preferredTimelineHeight: CGFloat?
    /// EDT-061: a height the user dragged the timeline to (0 = automatic).
    @AppStorage("editor.timeline.userHeight") var userTimelineHeight = 0.0
    @State var timelineResizeOrigin: CGFloat?
    @State var timelineHeightDraft: Double?
    @State var isEditorActive = true
    @State var isPreviewUpdateStatusRevealed = false
    @State var workspaceScreenSize = NSScreen.main?.visibleFrame.size
    @State var isWorkspaceReflowing = false
    @State var isWindowResizing = false
    /// Preview-only canvas shape transition (ratio / orientation changes).
    @State var canvasAspectMorph: EditorCanvasAspectMorph?
    @State var settledStageAspect: EditorStageAspectInput?
    @State var workspaceReflowTask: Task<Void, Never>?
    /// EDT-054: left library panel (media bin, subtitles, AI).
    @AppStorage("editor.libraryPanel.visible") var showsLibraryPanel = true
    @AppStorage("editor.libraryPanel.width") var libraryPanelWidth = 280.0
    @State var libraryResizeOrigin: Double?
    @State var libraryResizeDraft: Double?
    @AppStorage("editor.inspector.visible") var showsInspector = true
    @AppStorage("editor.inspector.width") var inspectorWidth = Double(EditorInspectorSizing.defaultContentWidth)
    @State var inspectorResizeOrigin: Double?
    @State var inspectorResizeDraft: Double?
    @FocusState var titleFieldFocused: Bool
    @FocusState var previewCanvasFocused: Bool
    /// A notification or another panel can take key status while this process
    /// remains active. Timeline-local gestures need that window boundary too;
    /// an application-level resign notification alone is insufficient.
    @State var windowDeactivationRevision: UInt64 = 0
    /// The last-focused primary clip remains `EditorStore.selection`; this set
    /// adds transient multi-selection for ranged export without changing the
    /// persisted project or the inspector's single-target editing semantics.
    @State var selectedPrimarySegmentIDs: Set<UUID> = []

    init(context: EditorSessionContext) {
        self.context = context
        _hostActions = ObservedObject(wrappedValue: context.hostActions)
        self.exporter = context.exporter
        _editorStore = StateObject(
            wrappedValue: EditorStore(
                sessionID: context.id,
                document: context.document,
                selection: .canvas
            )
        )
        _mediaSession = State(initialValue: context.makeMediaSession())
        _playbackController = State(initialValue: EditorPlaybackController())
        _timelineTrackVisibility = State(
            initialValue: AppPreferences.timelineTrackVisibility(
                for: context.document.project
            )
        )

    }

    var body: some View {
        GeometryReader { window in
            let layout = EditorWorkspaceLayout(size: window.size, screenSize: workspaceScreenSize)
            // Docked studio layout: a slim title bar, the stage with its
            // transport HUD, the inspector docked to the right edge, and the
            // timeline spanning the full width below. Panels meet at hairlines.
            VStack(spacing: 0) {
                editorToolbar(layout: layout)
                Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                GeometryReader { geometry in
                    let automaticHeight = layout.timelineHeight(
                        preferred: preferredTimelineHeight,
                        availableHeight: geometry.size.height
                    )
                    let maximumHeight = max(geometry.size.height - 220, 150)
                    let activeTimelineHeight = timelineHeightDraft ?? userTimelineHeight
                    let timelineHeight = activeTimelineHeight > 0
                        ? min(max(CGFloat(activeTimelineHeight), 150), maximumHeight) : automaticHeight
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Group {
                                if showsLibraryPanel {
                                    EditorLibraryPanel(editorStore: editorStore) {
                                        performWorkspaceReflow { showsLibraryPanel = false }
                                    }
                                    .equatable()
                                    .frame(width: libraryResizeDraft ?? libraryPanelWidth)
                                    .firstUseTourTarget("editor.library", in: .editor, highlight: .rounded(0))
                                    .overlay(alignment: .trailing) { libraryResizeHandle }
                                    .transition(.opacity)
                                } else {
                                    EditorLibraryRail { page in
                                        EditorLibraryPanel.remember(page)
                                        performWorkspaceReflow { showsLibraryPanel = true }
                                    }
                                    .firstUseTourTarget("editor.library", in: .editor, highlight: .rounded(0))
                                    .transition(.opacity)
                                }
                            }
                            .clipped()
                            Rectangle().fill(EditorTheme.hairline).frame(width: 1)
                            GeometryReader { stage in
                                editorStage(size: stage.size, layout: layout)
                            }
                            .background(EditorTheme.stage)
                            .onDrop(of: [EditorMediaDrag.mediaType, .fileURL], isTargeted: nil) { providers in
                                defer { EditorMediaDrag.endLocalDrag() }
                                return EditorMediaDrag.readAll(providers,
                                    onFailure: { hostActions.reportError(appLocalized("无法读取拖入的素材，请重新拖入。")) }) { items in
                                    let urls = items.compactMap { item -> URL? in
                                        if case let .file(url) = item { return url }
                                        return nil
                                    }
                                    let imported = editorStore.importMediaAssets(urls)
                                    let local = items.first { if case .file = $0 { return false }; return true }
                                    guard let asset = local.flatMap({ EditorMediaDrag.asset(for: $0, in: editorStore) })
                                        ?? imported.first else { return }
                                    place(EditorMediaPlacement(asset: asset))
                                }
                            }
                            if showsInspector {
                                Rectangle().fill(EditorTheme.hairline).frame(width: 1)
                                    .overlay { inspectorResizeHandle }
                                    .zIndex(2)
                                editorInspectorColumn()
                                    .transition(.opacity)
                            }
                        }
                        Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                            .overlay { timelineResizeHandle(current: timelineHeight, maximum: maximumHeight) }
                            .zIndex(2)
                        timeline(panelHeight: timelineHeight, layout: layout)
                            .background(EditorTheme.panelSurface)
                            .firstUseTourTarget("editor.timeline", in: .editor, highlight: .rounded(0))
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
        }
        // The title bar starts at the window's top edge; the native traffic
        // lights are re-centred on its midline by the lifecycle bridge.
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: EditorWorkspaceLayout.minimumWindowSize.width,
               minHeight: EditorWorkspaceLayout.minimumWindowSize.height)
        .background(EditorTheme.backgroundDeep)
        // 界面交互使用铂金强调；橙/红/绿只表达内容身份与录制状态。
        .tint(editorAccent)
        .font(.appUI(size: 13))
        .focusEffectDisabled()
        .firstUseTour(.editor, enabled: showsInspector && !showsExportSheet && !isCropping && !isNamingStylePreset && !showsShortcutCheatsheet)
        .environment(\.editorIsActive, isEditorActive)
        .onDisappear { workspaceReflowTask?.cancel() }
        .onChange(of: editorStore.selection) { _, selection in
            synchronizePrimarySegmentSelection(with: selection)
            explicitInspectorTab = EditorInspectorRouting
                .explicitTabAfterSelectionChange(
                    selection,
                    current: explicitInspectorTab
                )
        }
        .background {
            EditorWindowLifecycleBridge(
                projectTitle: projectDisplayTitle,
                onResignKey: {
                    resolveExternalAction(.windowDeactivation)
                    windowDeactivationRevision &+= 1
                },
                onActivityChanged: { active in
                    isEditorActive = active
                    playbackController.setPreviewActive(active)
                },
                onScreenSizeChanged: { workspaceScreenSize = $0 },
                onWindowResizingChanged: { isWindowResizing = $0 }
            )
            .frame(width: 0, height: 0)
        }
        .overlay(alignment: .topTrailing) {
            VStack(spacing: 0) {
                if let message = hostActions.errorMessage {
                    let revision = hostActions.errorRevision
                    EditorTransientNotice(message: message) {
                        guard hostActions.errorRevision == revision else { return }
                        hostActions.clearError()
                    }
                    .id(revision)
                    .transition(.opacity)
                }
            }
            .padding(.top, EditorChromeMetrics.titleBarHeight + 12)
            .padding(.trailing, 12)
            .animation(SpringMotion.fade, value: hostActions.errorRevision)
            .zIndex(20)
        }
        .sheet(item: $pendingRecordingImport) { batch in
            EditorRecordingImportSheet(previews: batch.previews, initialTime: recordingImportTime,
                playheadTime: playbackController.outputTime, outputDuration: mediaSession.outputDuration) { options, time in
                    guard let package = hostActions.projectPackageURL() else { throw RecordingImportError.changed }
                    _ = try await editorStore.importRecordingProjects(batch.previews, into: package, at: time,
                        sourceDurations: mediaSession.sourceDurations, options: options)
                }
        }
        .onChange(of: pendingRecordingImport?.id) { _, id in
            if id == nil { advanceRecordingImportQueue() }
        }
        .onReceive(EditorMenuBridge.shared.importRecordingRequest) { _ in chooseRecordingProject() }
        .sheet(isPresented: $showsExportSheet) {
            ExportSheet(
                wallpaperURLResolver: context.wallpaperURL,
                projectAssetURLResolver: context.projectAssetURL,
                projectDisplayName: projectDisplayTitle,
                exportScope: exportScope,
                exporter: exporter,
                editorStore: editorStore,
                mediaSession: mediaSession,
                playbackController: playbackController
            )
        }
        .sheet(isPresented: $showsShortcutCheatsheet) {
            EditorShortcutCheatsheet()
        }
        .sheet(isPresented: $isNamingStylePreset) {
            EditorScenePresetSheet(
                name: $stylePresetName,
                project: scenePresetEditingProject,
                sourceSize: scenePresetSourceSize,
                isUpdating: updatingStylePresetID != nil,
                isSaving: isSavingStylePreset,
                error: stylePresetError,
                nameConflict: stylePresetNameConflict,
                onCancel: { isNamingStylePreset = false },
                onSave: saveCurrentStylePreset
            )
        }
        .sheet(item: $pendingStylePreset) { preset in
            EditorScenePresetScopeSheet(
                preset: preset, project: editorStore.project, segments: scenePresetSegments,
                selectedIDs: $scenePresetSelectedIDs, appliesToAll: $scenePresetAppliesToAll,
                isApplying: isSavingStylePreset,
                onCancel: { pendingStylePreset = nil },
                onApply: { applyStylePreset(preset, segmentIDs: scenePresetApplicationIDs) }
            )
            .onChange(of: scenePresetApplicationIDs, initial: true) { _, ids in
                editorStore.scenePresetPreviewSegmentIDs = ids
            }
            .onDisappear { editorStore.scenePresetPreviewSegmentIDs = nil }
        }

        .appDialog(isPresented: Binding(
            get: { stylePresetNotice != nil },
            set: { if !$0 { stylePresetNotice = nil } }
        )) {
            AppDialog(title: "场景预设", message: stylePresetNotice ?? "", symbol: "rectangle.3.group",
                      actions: [.init(id: "acknowledge", title: "知道了", role: .primary)])
        }
        .onReceive(EditorMenuBridge.shared.exportRequest) { _ in
            // 菜单栏 ⌘E 与工具栏导出按钮同一条路径。
            presentExport(scope: .fullProject)
        }
        .onReceive(EditorMenuBridge.shared.toggleLibraryRequest) { _ in
            guard !isCropping else { return }
            performWorkspaceReflow { showsLibraryPanel.toggle() }
        }
        .onReceive(EditorMenuBridge.shared.quickPromptRequest) { _ in
            guard !isCropping else { return }
            withAnimation(SpringMotion.fade) { showsQuickPrompt.toggle() }
        }
        .onReceive(EditorMenuBridge.shared.revealLibraryRequest) { _ in
            if !showsLibraryPanel { performWorkspaceReflow { showsLibraryPanel = true } }
        }
        .onReceive(EditorMenuBridge.shared.toggleInspectorRequest) { _ in
            guard !isCropping else { return }
            performWorkspaceReflow { showsInspector.toggle() }
        }
        .onReceive(EditorMenuBridge.shared.shortcutCheatsheetRequest) { _ in
            guard !isCropping, !showsShortcutCheatsheet else { return }
            showsShortcutCheatsheet = true
        }
        .onReceive(EditorMenuBridge.shared.quitRequest) { _ in
            let needsPanelDismissal = showsExportSheet
                || showsShortcutCheatsheet
                || isNamingStylePreset
                || pendingStylePreset != nil
                || pendingRecordingImport != nil
            queuedRecordingImports.removeAll()
            recordingImportTask?.cancel()
            editorStore.recordingImportGeneration &+= 1
            pendingRecordingImport = nil
            showsExportSheet = false
            showsShortcutCheatsheet = false
            isNamingStylePreset = false
            pendingStylePreset = nil
            if needsPanelDismissal {
                // Let AppKit detach the SwiftUI sheet/alert before it asks the
                // editor window to close. The following terminate call still
                // uses the existing save barrier in windowShouldClose.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    NSApplication.shared.terminate(nil)
                }
            } else {
                NSApplication.shared.terminate(nil)
            }
        }
        .task(id: editorMediaRequest) {
            await mediaSession.prepare(editorMediaRequest)
        }
        .task(id: context.cameraTimingRequest(for: editorStore.project)) {
            await mediaSession.updateCameraTiming(
                context.cameraTimingRequest(for: editorStore.project)
            )
        }
        .task(id: EditorPlaybackInstallIdentity(
            lifecycle: mediaSession.lifecycle,
            cameraTimingRevision: mediaSession.cameraTimingRevision,
            normalizesAudioLoudness: normalizesAudioLoudness
        )) {
            let initialMix = EditorLiveAudioMixState(project: editorStore.previewProject)
            await playbackController.install(
                mediaSession.prepared,
                audio: initialMix.audio,
                primarySegmentAudioOverrides: initialMix.primarySegmentAudioOverrides,
                externalClips: initialMix.externalClips,
                speech: initialMix.speech,
                frameRate: editorStore.project.capture.captureFrameRate.rawValue,
                frameRatesBySource: editorStore.project.sources.reduce(into: [:]) {
                    $0[$1.id] = $1.capture.captureFrameRate.rawValue
                },
                cameraTimingRevision: mediaSession.cameraTimingRevision,
                normalizesAudioLoudness: normalizesAudioLoudness
            )
        }
        .task(id: mediaSession.lifecycle) {
            await prewarmReadyPointerTrack()
        }
        .background {
            EditorLiveAudioMixSyncView(
                editorStore: editorStore,
                audioPreviewChannel: editorStore.timelinePreview.audioChannel,
                playbackController: playbackController
            )
        }
        .onChange(of: timelineTrackVisibility) { _, visibility in
            AppPreferences.rememberTimelineTrackVisibility(
                visibility,
                for: editorStore.project
            )
            restoreSelectionAfterHidingTimelineTrack(visibility)
        }
        .onChange(of: mediaSession.cameraTimingErrorMessage) { _, message in
            if let message { hostActions.reportError(message) }
        }
        .onAppear {
            EditorMenuBridge.shared.currentRecordingSourceID = { [mediaSession, playbackController] in
                mediaSession.sourceID(at: playbackController.latestOutputTime)
            }
            editorStore.recordingDurations = { [mediaSession] in mediaSession.sourceDurations }
            editorStore.insertRecordingSourceHook = { id, time, range in
                insertRecordingSource(id, at: time, sourceRange: range)
            }
            editorStore.cropRecording = { id in beginCrop(sourceID: id) }
            editorStore.revealRecording = { id in
                EditorLibraryPanel.remember(.media)
                UserDefaults.standard.set("project", forKey: "editor.mediaLibrary.scope")
                UserDefaults.standard.set("recording", forKey: "editor.mediaLibrary.filter")
                editorStore.mediaRevealID = id
                if !showsLibraryPanel { performWorkspaceReflow { showsLibraryPanel = true } }
            }
            editorStore.requestRecordingImports = { urls, time in prepareRecordingImports(urls, at: time) }
            editorStore.placeMedia = { placement in place(placement) }
            editorStore.playheadTime = { [playbackController] in playbackController.outputTime }
            editorStore.seekPlayhead = { [playbackController] time in playbackController.seek(to: time) }
            editorStore.reportError = { [hostActions] message in hostActions.reportError(message) }
            editorStore.outputDuration = { [mediaSession] in mediaSession.outputDuration }
            AgentBridgeServer.shared.snapshotWallpaperURL = context.wallpaperURL
            AgentBridgeServer.shared.pointerEventsBySource = { [mediaSession] in mediaSession.pointerEventsBySource }
            AgentBridgeServer.shared.attach(store: editorStore, playback: playbackController, outputDuration: { [mediaSession] in mediaSession.outputDuration },
                                            recordingDurations: { [mediaSession] in mediaSession.sourceDurations },
                                            canvasSize: { [mediaSession, editorStore] in
                                                let size = mediaSession.canvasSourceSize(for: editorStore.project)
                                                guard size.width > 0, size.height > 0 else { return nil }
                                                let crop = editorStore.project.canvas.crop.clamped()
                                                let d = editorStore.project.canvas.pixelDimensions(
                                                    resolution: editorStore.project.exportSettings.resolution,
                                                    sourceAspectRatio: Double(size.width / size.height) * crop.width / crop.height,
                                                    sourcePixelSize: CanvasDimensions(width: Int(size.width), height: Int(size.height)))
                                                return CGSize(width: d.width, height: d.height)
                                            })
            AgentBridgeServer.shared.projectPackageURL = { [hostActions] in hostActions.projectPackageURL() }
            ProjectFiles.setPackage(hostActions.projectPackageURL())
            AgentChatModel.shared.loadConversation()
            savedStylePresets = EditorStylePresetStore.load()
            defaultStylePresetID = EditorStylePresetStore.defaultPresetID
            if let matching = savedStylePresets.first(where: { $0.matchesConfiguration(of: editorStore.project, zoomCreationScale: AppPreferences.rememberedZoomCreationScale) }) {
                activeStylePresetID = matching.id
                activeStyleSnapshot = matching
                activeStylePresetBackgroundSources = matching.backgroundAsset == nil ? [] : [editorStore.project.canvas.backgroundSource]
            }
            editorStore.attachUndoManager(undoManager)
            if editorStore.selection == nil {
                editorStore.selection = .canvas
            }
            synchronizePrimarySegmentSelection(with: editorStore.selection)
            installSpaceKeyMonitor()
            installTitleEditingMouseMonitor()
            EditorMenuBridge.shared.attachEditor(undoManager: undoManager, store: editorStore)
            refreshUndoAvailability()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { note in
            guard let manager = note.object as? UndoManager, manager === undoManager else { return }
            refreshUndoAvailability()
            presentUndoToast(redo: false, actionName: manager.redoActionName)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidRedoChange)) { note in
            guard let manager = note.object as? UndoManager, manager === undoManager else { return }
            refreshUndoAvailability()
            presentUndoToast(redo: true, actionName: manager.undoActionName)
        }
        .onChange(of: undoManager) { _, manager in
            editorStore.attachUndoManager(manager)
            EditorMenuBridge.shared.attachEditor(undoManager: manager, store: editorStore)
            refreshUndoAvailability()
        }
        // Not NSUndoManagerCheckpoint: reading canUndo/canRedo posts a
        // checkpoint itself, which would loop.
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidCloseUndoGroup)) { note in
            guard (note.object as? UndoManager) === undoManager else { return }
            DispatchQueue.main.async { refreshUndoAvailability() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidOpenUndoGroup)) { note in
            guard (note.object as? UndoManager) === undoManager else { return }
            DispatchQueue.main.async { refreshUndoAvailability() }
        }
        .onChange(of: editorStore.revision) { _, _ in refreshUndoAvailability() }
        .onDisappear { handleEditorDisappear() }
    }

    var scenePresetSourceDimensions: CanvasDimensions {
        let size = scenePresetSourceSize
        return CanvasDimensions(width: max(Int(size.width.rounded()), 2), height: max(Int(size.height.rounded()), 2))
    }

    func prewarmReadyPointerTrack() async {
        guard case .ready = mediaSession.lifecycle,
              let pointerTrack = mediaSession.mediaPlan?.pointer else { return }
        let motion = editorStore.project.motion
        guard motion.cursor == .smooth else { return }
        let worker = Task.detached(priority: .utility) {
            pointerTrack.prewarmCursorSpring(motion: motion)
        }
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    var selectedInspector: InspectorTab {
        get {
            explicitInspectorTab
                ?? EditorInspectorRouting.tab(for: editorStore.selection)
        }
        nonmutating set {
            let order = InspectorTab.allCases
            inspectorMovesDown = (order.firstIndex(of: newValue) ?? 0) >= (order.firstIndex(of: selectedInspector) ?? 0)
            explicitInspectorTab = newValue
            if newValue == .opening {
                editorStore.selection = .canvas
                return
            }
            switch newValue {
            case .frame: editorStore.selection = .canvas
            case .opening: break
            case .zoom:
                if selectedZoomID == nil { editorStore.selection = .zoomTrack }
            case .cursor: editorStore.selection = .cursor
            case .camera: editorStore.selection = .camera
            case .audio:
                // A primary clip remains the active object while the audio
                // page is open; otherwise there would be no clip left for the
                // per-segment volume control to edit.
                if case .primarySegment = editorStore.selection { break }
                editorStore.selection = .audio(sourceHasAudio ? .system : .microphone)
            }
        }
    }

    var sourceHasAudio: Bool { mediaSession.hasSystemAudio }
    var microphoneHasAudio: Bool { mediaSession.hasMicrophoneAudio }

    /// A hidden row can no longer explain or reselect the clip being edited.
    /// Leave the authored animation untouched, but return the inspector to the
    /// matching track/global context as soon as its selected row is hidden.
    func restoreSelectionAfterHidingTimelineTrack(
        _ visibility: EditorTimelineTrackVisibility
    ) {
        let fallback: EditorSelection?
        switch editorStore.selection {
        case .zoom where !visibility.contains(.zoom):
            fallback = .zoomTrack
        case .screenMotion where !visibility.contains(.screenMotion):
            fallback = .screenMotionTrack
        case .cameraMotion where !visibility.contains(.cameraMotion):
            fallback = .camera
        case .mosaic where !visibility.contains(.mosaic):
            fallback = .canvas
        case .sticker where !visibility.contains(.sticker):
            fallback = .canvas
        default:
            fallback = nil
        }
        guard let fallback else { return }
        editorStore.cancelInteraction()
        editorStore.selection = fallback
    }

    /// Crop mode is not independent view state. The interaction draft is the
    /// single owner of both the active tool and its preview project, so every
    /// toolbar, inspector and canvas branch observes the same fact.
    var cropPresentation: EditorCropPresentation {
        editorStore.cropPresentation
    }

    var isCropping: Bool {
        cropPresentation.isActive
    }

    var editorMediaRequest: EditorMediaRequest {
        context.mediaRequest(for: editorStore.project)
    }

    var selectedZoomID: UUID? {
        get {
            guard case let .zoom(id) = editorStore.selection else { return nil }
            return id
        }
        nonmutating set {
            editorStore.selection = newValue.map(EditorSelection.zoom) ?? .zoomTrack
        }
    }

    var selectedInspectorBinding: Binding<InspectorTab> {
        Binding(get: { selectedInspector }, set: { selectedInspector = $0 })
    }
}

/// Narrow observer that forwards live audio fader/mute previews from
/// `timelinePreview` to `AVAudioMix` without forcing root `EditorView`
/// rebuilds on every slider tick.
private struct EditorLiveAudioMixSyncView: View {
    @ObservedObject var editorStore: EditorStore
    @ObservedObject var audioPreviewChannel: EditorPreviewChannel
    let playbackController: EditorPlaybackController

    var body: some View {
        let _ = audioPreviewChannel.generation
        let mix = EditorLiveAudioMixState(project: editorStore.previewProject)
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: mix) { _, updated in
                playbackController.updateAudio(
                    updated.audio,
                    primarySegmentAudioOverrides: updated.primarySegmentAudioOverrides,
                    externalClips: updated.externalClips,
                    speech: updated.speech
                )
            }
    }
}
