import AppKit
import AVKit
import Combine
import QuartzCore
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

/// Only the inspector column reads its route. A navigation-only change should
/// not cause the enclosing geometry reader to rebuild the stage and timeline.
@MainActor @Observable
final class EditorInspectorRoute {
    var explicitTab: InspectorTab?
    var page: EditorSettingsPage?
    var showsClipCanvas = false

    func openMonitorBackground() {
        showsClipCanvas = false
        explicitTab = .frame
        page = .background
    }

    /// Routing lives with the workspace so hiding the column, including in
    /// compact windows, does not discard a clip's task or skip a selection.
    func followSelection(from previous: EditorSelection?, to next: EditorSelection?, in project: RecorderProject) {
        explicitTab = EditorInspectorRouting.explicitTabAfterSelectionChange(next, current: explicitTab)
        if case .primarySegment = previous, case let .primarySegment(id) = next {
            if let page, let segment = project.timeline.recordingSegment(id: id),
               !EditorClipCanvasTools(segment: segment, project: project).supports(page) {
                self.page = nil
            }
            return
        }
        if showsClipCanvas { showsClipCanvas = false }
        if next == .canvas, page == .opening, explicitTab == .opening { return }
        if next == .canvas, page == .background || page == .screenEffects, explicitTab == .frame { return }
        let destination = EditorInspectorRouting.page(for: next)
        if page != destination { page = destination }
    }
}

/// The history buttons can change without rebuilding the monitor, inspector
/// or the scroll document. Their model belongs to this editor's undo manager.
@MainActor @Observable
final class EditorHistoryAvailability {
    var canUndo = false
    var canRedo = false
}

/// Evaluate the closure in a child body. Reading the project title, history,
/// or an individual track should invalidate the corresponding surface only.
struct EditorViewScope<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

struct EditorView: View {
    let context: EditorSessionContext
    let hostActions: EditorHostActions
    /// `ExportSheet` observes `exporter` directly; observing it on the root
    /// `EditorView` would rebuild the entire studio 15×/s behind the sheet.
    let exporter: VideoExporter
    @State var editorStore: EditorStore
    @State var mediaSession: EditorMediaSession
    @State var playbackController: EditorPlaybackController
    /// The bin's preview takes over the monitor, so the stage observes it:
    /// previewing swaps the progress row and the canvas bar for the file's.
    @ObservedObject var assetMonitor = EditorAssetMonitor.shared
    @Environment(\.undoManager) var undoManager
    @Environment(\.colorScheme) var workspaceColorScheme
    @State var showsCompositionGrid = false
    @State var pendingRecordingImport: RecordingImportBatch?
    @State var queuedRecordingImports: [([URL], TimeInterval?)] = []
    @State var recordingImportTask: Task<Void, Never>?
    @State var showsExportSheet = false
    @State var exportPreferences = EditorExportPreferenceSession()
    @State var exportScope: EditorExportScope = .fullProject
    @State var showsShortcutCheatsheet = false
    /// UndoManager's flags are not observable; mirror them from its notices.
    @State var history = EditorHistoryAvailability()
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
    @State var usesDefaultPresetCrop = false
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
    @State var inspectorRoute = EditorInspectorRoute()
    @State var showsQuickPrompt = false
    @State var showsRecentProjects = false
    @State var selectedRecentProject: URL?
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
    @State var workspaceScreenSize = NSScreen.main?.visibleFrame.size
    @State var isWorkspaceReflowing = false
    @State var reflowGeneration = 0
    @State var prefersBin = false
    @State var isWindowResizing = false
    @StateObject private var zoomSession = EditorWindowZoomSession()

    // The monitor itself retains its dimensions during a double-click.
    // Leave the selection and overlay hierarchy mounted until it settles.
    var isResizingMonitor: Bool { isWorkspaceReflowing || isWindowResizing }

    /// Preview-only canvas shape transition (ratio / orientation changes).
    @State var canvasAspectMorph: EditorCanvasAspectMorph?
    @State var settledStageAspect: EditorStageAspectInput?
    @State var workspaceReflowTask: Task<Void, Never>?
    /// EDT-054: left library panel (media bin, subtitles, AI).
    @AppStorage("editor.libraryPanel.visible") var showsLibraryPanel = true
    @AppStorage("editor.libraryPanel.width") var libraryPanelWidth = EditorPanelLayout.defaultLibraryWidth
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

    init(context: EditorSessionContext) {
        self.context = context
        hostActions = context.hostActions
        self.exporter = context.exporter
        let store = EditorStore(sessionID: context.id, document: context.document, selection: .canvas)
        let playback = EditorPlaybackController()
        if let position = context.playhead?.time, position > 0 { playback.latestOutputTime = position }
        // Resolve the resting scene before the inspector builds its bindings.
        store.sceneEditingSegmentID = store.project.timeline.recordingSegment(
            atOutputTime: playback.restingClock.time
        )?.id
        store.trackLocks.showNotice = { [weak actions = context.hostActions] in actions?.reportError($0) }
        _editorStore = State(initialValue: store)
        _mediaSession = State(initialValue: context.makeMediaSession())
        _playbackController = State(initialValue: playback)
        _timelineTrackVisibility = State(
            initialValue: AppPreferences.timelineTrackVisibility(
                for: context.document.project
            )
        )

    }

    var body: some View {
        GeometryReader { window in
            // Native window zoom changes the proposed size every display tick.
            // Keep the expensive contents of each column at one layout until
            // AppKit finishes. Interactive edge drags still reflow normally.
            let windowZoom = zoomSession.layout
            let size = window.size
            let base = windowZoom?.source ?? size
            let layout = EditorWorkspaceLayout(size: base, screenSize: workspaceScreenSize)
            let panels = panelLayout(width: base.width)
            let mode = editorStore.monitorMode
            // Docked studio layout: a slim title bar, the stage with its
            // transport HUD, the inspector docked to the right edge, and the
            // timeline spanning the full width below. Panels meet at hairlines.
            VStack(spacing: 0) {
                ZStack {
                    if mode.focused { screeningTitle.transition(.opacity) }
                    else { editorToolbar(layout: layout, width: base.width).transition(.opacity) }
                }
                .zIndex(1)
                Rectangle().fill(mode.focused ? EditorTheme.stage : EditorTheme.hairline).frame(height: 1)
                    .environment(\.colorScheme, mode.focused ? .dark : workspaceColorScheme)
                GeometryReader { geometry in
                    let availableHeight = windowZoom?.bodyHeight ?? geometry.size.height
                    let automaticHeight = layout.timelineHeight(
                        preferred: preferredTimelineHeight,
                        availableHeight: availableHeight
                    )
                    let maximumHeight = layout.maximumTimelineHeight(availableHeight: availableHeight)
                    let activeTimelineHeight = timelineHeightDraft ?? userTimelineHeight
                    let timelineHeight = activeTimelineHeight > 0
                        ? min(max(CGFloat(activeTimelineHeight), 150), maximumHeight) : automaticHeight
                    let bottomHeight = mode.focused ? 0 : 1 + timelineHeight
                    let sideHeight = windowZoom.map { max(1, $0.maximumBodyHeight - bottomHeight) }
                    let stageSize = windowZoom.map {
                        $0.stageSize(panels: panels, hidesSides: mode.hidesSides, bottomHeight: bottomHeight)
                    }
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            // Keep one tour anchor while startup sizing or a live
                            // resize swaps the media shelf for the narrow rail.
                            ZStack(alignment: .leading) {
                                if panels.hasBin {
                                    EditorLibraryPanel(editorStore: editorStore, mediaSession: mediaSession,
                                                       restingClock: playbackController.restingClock, command: performShelfCommand) {
                                        setBinVisible(false)
                                    }
                                    .equatable()
                                    .frame(width: panels.leading)
                                    .overlay(alignment: .trailing) { libraryResizeHandle }
                                    .transition(.opacity)
                                } else {
                                    EditorLibraryRail { page in
                                        editorStore.libraryPage = page
                                        setBinVisible(true)
                                    }
                                    .transition(.opacity)
                                }
                            }
                            .modifier(EditorZoomColumn(height: sideHeight))
                            .frame(width: panels.leading)
                            .monitorPane(hidden: mode.hidesSides, width: panels.leading)
                            .firstUseTourTarget("editor.library", in: .editor, highlight: .rounded(0))
                            Rectangle().fill(EditorTheme.hairline).frame(width: mode.hidesSides ? 0 : 1)
                            GeometryReader { stage in
                                editorStage(size: stageSize ?? stage.size, layout: layout)
                            }
                            .background(EditorTheme.stage)
                            .environment(\.colorScheme, mode.focused ? .dark : workspaceColorScheme)
                            .onDrop(of: [EditorMediaDrag.mediaType, .fileURL], isTargeted: nil) { providers in
                                defer { EditorMediaDrag.endLocalDrag() }
                                guard !isCropping, !monitorFocused else { return false }
                                return EditorMediaDrag.readAll(providers,
                                    onFailure: { hostActions.reportError(appLocalized("无法读取拖入的素材，请重新拖入。")) }) { items in
                                    let urls = items.compactMap { item -> URL? in
                                        if case let .file(url) = item { return url }
                                        return nil
                                    }
                                    let imported = editorStore.importMediaAssets(urls)
                                    let local = items.first { if case .file = $0 { return false }; return true }
                                    if case let .movement(mode) = local {
                                        performShelfCommand(.movement(mode))
                                        return
                                    }
                                    if case let .score(cue, range) = local {
                                        performShelfCommand(.addScore(cue, range))
                                        return
                                    }
                                    if case let .titleTemplate(id, digest) = local {
                                        performShelfCommand(.titleTemplate(id, digest))
                                        return
                                    }
                                    if case let .titleScene(scene) = local {
                                        performShelfCommand(.titleScene(scene, onMain: !scene.isOverlay))
                                        return
                                    }
                                    if case let .title(title) = local {
                                        performShelfCommand(.addTitle(title))
                                        return
                                    }
                                    guard let asset = local.flatMap({ EditorMediaDrag.asset(for: $0, in: editorStore) })
                                        ?? imported.first else { return }
                                    place(EditorMediaPlacement(asset: asset, sourceRange: local?.sourceRange))
                                }
                            }
                            if panels.hasInspector {
                                Rectangle().fill(EditorTheme.hairline).frame(width: mode.hidesSides ? 0 : 1)
                                    .overlay { if !mode.hidesSides { inspectorResizeHandle } }
                                    .zIndex(2)
                                editorInspectorColumn(width: panels.trailing)
                                    .modifier(EditorZoomColumn(height: sideHeight))
                                    .frame(width: panels.trailing)
                                    .monitorPane(hidden: mode.hidesSides, width: panels.trailing)
                                    .transition(.opacity)
                            }
                        }
                        Rectangle().fill(EditorTheme.hairline).frame(height: mode.focused ? 0 : 1)
                            .overlay {
                                if !mode.focused {
                                    timelineResizeHandle(current: timelineHeight, maximum: maximumHeight)
                                }
                            }
                            .zIndex(2)
                        timeline(panelHeight: timelineHeight, layout: layout)
                            .background(EditorTheme.panelSurface)
                            .frame(height: timelineHeight)
                            .frame(height: mode.focused ? 0 : timelineHeight, alignment: .top)
                            .clipped()
                            .opacity(mode.focused ? 0 : 1)
                            .accessibilityHidden(mode.focused)
                            .allowsHitTesting(!mode.focused && !isCropping)
                            .firstUseTourTarget("editor.timeline", in: .editor, highlight: .rounded(0))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        // The title bar starts at the window's top edge; the native traffic
        // lights are re-centred on its midline by the lifecycle bridge.
        // The window enforces its minimum. A second minimum in SwiftUI
        // applies below the traffic lights and clips the bottom overview.
        .ignoresSafeArea(.container, edges: .top)
        .background(EditorTheme.backgroundDeep)
        .tint(EditorTheme.accent)
        .font(.appUI(size: 13))
        .focusEffectDisabled()
        .firstUseTour(.editor, enabled: !editorStore.monitorMode.hidesSides && !showsExportSheet && !isCropping && !isNamingStylePreset && !showsShortcutCheatsheet)
        .environment(\.editorIsActive, isEditorActive)
        .onDisappear {
            exportPreferences.cancel()
            endSplitterDrag()
            workspaceReflowTask?.cancel()
            reflowGeneration &+= 1
            isWorkspaceReflowing = false
        }
        .background {
            EditorSelectionObserver(store: editorStore, initial: true) { previous, selection in
                if previous != selection { synchronizePrimarySegmentSelection(with: selection) }
                inspectorRoute.followSelection(from: previous, to: selection, in: editorStore.previewProject)
            }
        }
        .background {
            EditorViewScope {
                EditorWindowLifecycleBridge(
                    projectTitle: projectDisplayTitle,
                    onResignKey: {
                        endSplitterDrag()
                        // The crop ratio card is a key child of the editor. Its
                        // number fields still belong to the same crop gesture.
                        if isCropping, editorWindow?.childWindows?.contains(where: {
                            $0.identifier?.rawValue == "editor.content-sized-popover"
                        }) == true { return }
                        EditorLibraryPanel.remember(editorStore.libraryPage)
                        resolveExternalAction(.windowDeactivation)
                        windowDeactivationRevision &+= 1
                    },
                    onActivityChanged: { active in
                        if !active, isCropping { resolveExternalAction(.windowDeactivation) }
                        isEditorActive = active
                        playbackController.setPreviewActive(active)
                    },
                    onScreenSizeChanged: { workspaceScreenSize = $0 },
                    onWindowResizingChanged: { active in
                        if active, let editorWindow,
                           let target = EditorWindowZoomState.activeTargetFrame(for: editorWindow) {
                            zoomSession.layout = EditorWindowZoomLayout(source: editorWindow.frame.size, target: target.size)
                        } else if !active, zoomSession.layout != nil {
                            zoomSession.finish()
                        } else {
                            isWindowResizing = active
                        }
                    }
                )
                .frame(width: 0, height: 0)
                .onChange(of: editorStore.revision) { _, _ in refreshUndoAvailability() }
            }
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
        .onReceive(EditorMenuBridge.shared.recentProjectsRequest) { _ in
            guard !isCropping, !isEditingTitle, recordingImportTask == nil else { return }
            playbackController.pause()
            showsRecentProjects = true
        }
        .onReceive(EditorMenuBridge.shared.toggleRecorderRequest) { _ in
            guard !isCropping, !isEditingTitle, recordingImportTask == nil else { return }
            WindowCoordinator.toggleRecorder(from: editorWindow)
        }
        .sheet(item: $editorStore.titleWorkshop) { request in
            TitleWorkshop(store: editorStore, request: request, aspect: titlePreviewAspect)
                .onAppear {
                    playbackController.pause()
                    EditorAssetMonitor.shared.returnToProgramme()
                }
        }
        .sheet(isPresented: $showsRecentProjects, onDismiss: openSelectedProject) {
            recentProjectsPanel
        }
        .sheet(item: $pendingRecordingImport) { batch in
            EditorRecordingImportSheet(previews: batch.previews) { options in
                guard let package = hostActions.projectPackageURL() else { throw RecordingImportError.changed }
                _ = try await editorStore.importRecordingProjects(batch.previews, into: package,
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
            setBinVisible(editorStore.monitorMode.hidesSides || !currentPanels.hasBin)
        }
        .onReceive(EditorMenuBridge.shared.showAssistantRequest) { _ in
            guard !isCropping else { return }
            showsQuickPrompt = false
            if monitorFocused { toggleFocusedMonitor() }
            editorStore.libraryPage = .ai
            setBinVisible(true)
        }
        .onReceive(EditorMenuBridge.shared.quickPromptRequest) { _ in
            guard !isCropping else { return }
            if monitorFocused { toggleFocusedMonitor() }
            withAnimation(SpringMotion.fade) { showsQuickPrompt.toggle() }
        }
        .onReceive(EditorMenuBridge.shared.revealLibraryRequest) { _ in
            setBinVisible(true)
        }
        .onReceive(EditorMenuBridge.shared.toggleInspectorRequest) { _ in
            guard !isCropping else { return }
            toggleInspector()
        }
        .onReceive(EditorMenuBridge.shared.shortcutCheatsheetRequest) { _ in
            guard !isCropping, !showsShortcutCheatsheet else { return }
            showsShortcutCheatsheet = true
        }
        .onReceive(EditorMenuBridge.shared.prepareForQuit) { preparation in
            preparation.isDismissingPanel = showsExportSheet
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
        }
        .background {
            EditorExportPreparationHost(context: context, store: editorStore, mediaSession: mediaSession,
                playback: playbackController, previewingAsset: assetMonitor.previewing != nil,
                showingExport: showsExportSheet && exportScope.outputRange == nil,
                preferences: exportPreferences)
            EditorMediaSessionSync(context: context, editorStore: editorStore, mediaSession: mediaSession,
                                   playbackController: playbackController, normalizesAudioLoudness: normalizesAudioLoudness)
                .equatable()
                // Re-subscribe to the current document with the new asset
                // resolver. The editor, transport and media session stay alive.
                .id(context.projectIdentity.packageURL)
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
            editorStore.recordingDurations = { [mediaSession] in mediaSession.sourceDurations }
            editorStore.insertRecordingSourceHook = { id, time, range in
                insertRecordingSource(id, at: time, sourceRange: range)
            }
            editorStore.cropRecording = { id in beginCrop(sourceID: id) }
            editorStore.revealRecording = { id in
                editorStore.libraryPage = .media
                UserDefaults.standard.set("project", forKey: "editor.mediaLibrary.scope")
                UserDefaults.standard.set("recording", forKey: "editor.mediaLibrary.filter")
                editorStore.mediaRevealID = id
                setBinVisible(true)
            }
            editorStore.requestRecordingImports = { urls, time in prepareRecordingImports(urls, at: time) }
            editorStore.placeMedia = { placement in place(placement) }
            editorStore.playheadTime = { [playbackController] in playbackController.outputTime }
            editorStore.seekPlayhead = { [playbackController] time in playbackController.seek(to: time) }
            editorStore.reportError = { [hostActions] message in hostActions.reportError(message) }
            editorStore.outputDuration = { [mediaSession] in mediaSession.outputDuration }
            AgentBridgeServer.shared.snapshotWallpaperURL = context.wallpaperURL
            AgentBridgeServer.shared.pointerEventsBySource = { [mediaSession] in mediaSession.pointerEventsBySource }
            AgentBridgeServer.shared.attach(store: editorStore, playback: playbackController,
                                            titleMediaSession: mediaSession, outputDuration: { [mediaSession] in mediaSession.outputDuration },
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
            if AgentBridgeServer.shared.videoExport?.exporter !== exporter {
                AgentBridgeServer.shared.videoExport = AgentVideoExport(exporter: exporter, asset: context.projectAssetURL,
                    sourceSize: { [mediaSession] project in mediaSession.canvasSourceSize(for: project) })
            }
            AgentBridgeServer.shared.projectPackageURL = { [hostActions] in hostActions.projectPackageURL() }
            ProjectFiles.setPackage(hostActions.projectPackageURL())
            AgentChatModel.shared.loadConversation()
            savedStylePresets = EditorStylePresetStore.load()
            defaultStylePresetID = EditorStylePresetStore.defaultPresetID
            usesDefaultPresetCrop = EditorStylePresetStore.usesDefaultCrop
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
        .onDisappear { handleEditorDisappear() }
    }

    var scenePresetSourceDimensions: CanvasDimensions {
        let size = scenePresetSourceSize
        return CanvasDimensions(width: max(Int(size.width.rounded()), 2), height: max(Int(size.height.rounded()), 2))
    }

    var selectedInspector: InspectorTab {
        get {
            if case .primarySegment = editorStore.selection, let page = inspectorRoute.page {
                return page.tab
            }
            return inspectorRoute.explicitTab ?? EditorInspectorRouting.tab(for: editorStore.selection)
        }
        nonmutating set {
            // Selecting another frame page usually changes only the inspector.
            // A redundant @Published selection would also invalidate the stage
            // and timeline, including the current playback preview.
            if inspectorRoute.explicitTab != newValue, selectedInspector != newValue {
                inspectorRoute.explicitTab = newValue
            }
            if case .primarySegment = editorStore.selection, newValue != .opening { return }
            let target: EditorSelection
            switch newValue {
            case .frame, .opening: target = .canvas
            case .zoom:
                guard selectedZoomID == nil else { return }
                target = .zoomTrack
            case .cursor: target = .cursor
            case .camera: target = .camera
            case .audio: target = .audio(sourceHasAudio ? .system : .microphone)
            }
            if editorStore.selection != target { editorStore.selection = target }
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
        case .screenEffect where !visibility.contains(.mosaic), .mosaic where !visibility.contains(.mosaic):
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
    let editorStore: EditorStore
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

/// Keep selection routing outside the workspace layout's dependency graph.
struct EditorSelectionObserver: View {
    let store: EditorStore
    var initial = false
    let changed: (EditorSelection?, EditorSelection?) -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: store.selection, initial: initial, changed)
    }
}

/// Only the document and media lifecycle determine transport configuration.
/// Inspector navigation and viewport movement do not rederive it.
struct EditorMediaSessionSync: View, Equatable {
    @State private var request: EditorMediaRequest?
    @State private var timing: EditorCameraTimingRequest?
    let context: EditorSessionContext
    let editorStore: EditorStore
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    let normalizesAudioLoudness: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.editorStore === rhs.editorStore && lhs.mediaSession === rhs.mediaSession
            && lhs.playbackController === rhs.playbackController
            && lhs.normalizesAudioLoudness == rhs.normalizesAudioLoudness
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            // Consume the published value, not a read of document.project
            // during objectWillChange, which can still be the pre-delete edit.
            .onReceive(context.document.$project) { project in
                let next = context.mediaRequest(for: project)
                playbackController.cancelSupersededPlayback(for: next.sourceSequence)
                if request != next { request = next }
                let nextTiming = context.cameraTimingRequest(for: project)
                if timing != nextTiming { timing = nextTiming }
            }
            .task(id: request) { [request] in
                guard let request, !Task.isCancelled else { return }
                let project = editorStore.project
                playbackController.anticipateOpening(request, audio: project.audio,
                    recordsSystemAudio: project.capture.recordsSystemAudio)
                var priming: Task<Void, Never>?
                if playbackController.isPreviewActive, !playbackController.isPlaying,
                   case .edited(let clips) = request.sourceSequence, let first = clips.first,
                   first.media?.motionPath != nil, playbackController.outputTime < first.outputDuration,
                   mediaSession.prepared?.plan.primary.slices.first?.segmentID != first.id {
                    let time = playbackController.outputTime
                    let primary = mediaSession.sourceDisplaySize(for: RecordingSource.primaryID)
                    let canvas = primary == nil ? nil : mediaSession.canvasSourceSize(for: project)
                    priming = Task(priority: .userInitiated) { @MotionPreparationActor in
                        guard HTMLMotionPreviewBuffer.lifted == nil, !Task.isCancelled,
                              PreviewMotionBudget.canPrefetch(thermalState: ProcessInfo.processInfo.thermalState,
                                                              lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
                        else { return }
                        let aspect = await PreviewMotionLookup.openingSize(project: project, at: time,
                            primary: primary, source: request.source?.url, canvasSource: canvas)
                        HTMLMotionPreviewBuffer.prepareOpening(first, at: time, root: request.packageURL, aspect: aspect)
                    }
                }
                await mediaSession.prepare(request)
                // Once the player is ready its own preview owns any new work.
                priming?.cancel()
                if !Task.isCancelled, case .failed = mediaSession.lifecycle {
                    playbackController.cancelSupersededPlayback(for: nil)
                    playbackController.outputWarmup.cancel()
                }
            }
            .task(id: timing) { [timing] in
                guard let timing, !Task.isCancelled else { return }
                await mediaSession.updateCameraTiming(timing)
            }
            .task(id: EditorPlaybackInstallIdentity(
                lifecycle: mediaSession.lifecycle,
                packageURL: mediaSession.prepared?.request.packageURL,
                cameraTimingRevision: mediaSession.cameraTimingRevision,
                normalizesAudioLoudness: normalizesAudioLoudness
            )) {
                // There is no previous player to retire until the first
                // successful preparation. The media session already reports
                // opening progress and failure, including missing resources.
                if mediaSession.prepared == nil, playbackController.lifecycle == .empty { return }
                let initialMix = EditorLiveAudioMixState(project: editorStore.previewProject)
                let rates: [UUID: Int] = editorStore.project.sources.reduce(into: [:]) { values, source in
                    values[source.id] = source.capture.captureFrameRate.rawValue
                }
                await playbackController.install(
                    mediaSession.prepared,
                    audio: initialMix.audio,
                    primarySegmentAudioOverrides: initialMix.primarySegmentAudioOverrides,
                    externalClips: initialMix.externalClips,
                    speech: initialMix.speech,
                    frameRate: editorStore.project.capture.captureFrameRate.rawValue,
                    frameRatesBySource: rates,
                    cameraTimingRevision: mediaSession.cameraTimingRevision,
                    normalizesAudioLoudness: normalizesAudioLoudness
                )
            }
            .task(id: mediaSession.lifecycle) {
                await prewarmReadyPointerTrack()
            }
    }

    func prewarmReadyPointerTrack() async {
        guard case .ready = mediaSession.lifecycle,
              let pointerTrack = mediaSession.mediaPlan?.pointer else { return }
        let motion = editorStore.project.motion
        guard motion.cursor == .smooth || motion.cursor == .glide else { return }
        let worker = Task.detached(priority: .utility) {
            pointerTrack.prewarmCursorSpring(motion: motion)
        }
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}

/// Keep both columns at least as tall as the larger window. Reveal the
/// existing rows from the top instead of resizing two scrolling trees.
private struct EditorZoomColumn: ViewModifier {
    let height: CGFloat?

    func body(content: Content) -> some View {
        EditorTheme.panelSurface.overlay(alignment: .topLeading) {
            content.frame(height: height)
        }
        .clipped()
    }
}

/// The first new geometry reads the source size directly. Publishing at
/// willStartLiveResize would lay out the whole workspace twice before the
/// window has moved a single point. Publish once when AppKit lets go.
private final class EditorWindowZoomSession: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    @MainActor var layout: EditorWindowZoomLayout?

    @MainActor func finish() {
        objectWillChange.send()
        layout = nil
    }
}

private struct EditorWindowZoomLayout {
    let source: CGSize
    let target: CGSize
    private var chromeHeight: CGFloat { EditorChromeMetrics.titleBarHeight + 1 }
    var bodyHeight: CGFloat { max(1, source.height - chromeHeight) }
    var maximumBodyHeight: CGFloat { max(bodyHeight, target.height - chromeHeight) }

    func stageSize(panels: EditorPanelLayout, hidesSides: Bool, bottomHeight: CGFloat) -> CGSize {
        let sides = hidesSides ? 0 : panels.leading + panels.trailing + (panels.hasInspector ? 2 : 1)
        return CGSize(width: max(1, source.width - sides), height: max(1, bodyHeight - bottomHeight))
    }
}
