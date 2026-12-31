import AppKit
import Foundation
import RecorderCore
import SwiftUI

enum EditorMotionInspectorMode: String, CaseIterable, Identifiable {
    case zoom
    case screen3D

    var id: String { rawValue }
}

private enum ShotInspectorPage: String, CaseIterable {
    case framing = "构图"
    case timing = "过渡"
    case effects = "画面效果"
}

private enum EditorInspectorSelectionKind: Hashable {
    case canvas
    case screen
    case primarySegment
    case crop
    case zoomTrack
    case zoom
    case screenMotionTrack
    case screenMotion
    case cursor
    case camera
    case cameraMotion
    case audio
    case screenEffect
    case mosaic
    case sticker
    case animation
    case audioClip
    case subtitle
    case videoClip
}

private enum EditorInspectorScrollContext: Hashable {
    case overview
    case clipCanvas
    case crop
    case selection(EditorInspectorSelectionKind)
    case shot(EditorMotionInspectorMode, ShotInspectorPage)
    case tab(InspectorTab)
    case frameTab(FrameInspectorTab)
    case settings(EditorSettingsPage)
}

/// Owns inspector navigation, controls, and interactive undo grouping. The
/// parent editor coordinates crop completion and provides system-facing work.
struct EditorInspectorView: View, Equatable {
    let editorStore: EditorStore
    @ObservedObject private var timelinePreview: EditorTimelineInteractionState
    let mediaSession: EditorMediaSession
    let playbackController: EditorPlaybackController
    private let restingClock: EditorPlaybackRestingClock

    let cursorAssets: [ResolvedCursorAsset]
    @Binding var selectedInspector: InspectorTab
    @Binding var isCameraSyncEditing: Bool
    @Binding var visibleTimelineTracks: EditorTimelineTrackVisibility
    let isCropping: Bool
    @Binding var cropDraft: NormalizedCrop
    let onMovement: (ZoomPaceMode) -> Void
    /// Parameter panel width. Tool navigation is owned by the workspace.
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let canCollapse: Bool
    let onChooseWallpaper: () async -> BackgroundSource?
    let onError: (String) -> Void

    @AppStorage(AppPreferences.recordsKeyboardHintsKey) var recordsKeyboardHints = false
    @State private var expandedPanels: Set<InspectorInlineSection> = []
    @State var savedLayoutPresets: [SavedLayoutPreset] = []
    @State var isNamingLayoutPreset = false
    @State var layoutPresetName = ""
    @State var isCameraMaskFramingExpanded = false
    private var motionInspectorMode: EditorMotionInspectorMode {
        switch editorStore.selection {
        case .screenMotionTrack, .screenMotion: .screen3D
        default: .zoom
        }
    }
    @State private var shotPage: ShotInspectorPage = .framing
    private var shotPages: [ShotInspectorPage] {
        guard stackLevel == .object, selectedInspector == .zoom, !isGroupSelection, !isCropping else { return [] }
        switch editorStore.selection {
        case .zoom:
            guard let index = selectedZoomAnimationIndex else { return [] }
            return editorStore.previewProject.zoomAnimations[index].target == .recording
                ? ShotInspectorPage.allCases : [.framing, .timing]
        case .screenMotion: return ShotInspectorPage.allCases
        default: return []
        }
    }

    @Binding private var showsClipCanvas: Bool
    /// Restoring a settings page and opening it interactively must resolve
    /// the same controls, including on a fresh inspector instance.
    var selectedFrameInspectorTab: FrameInspectorTab {
        settingsPage?.frameTab ?? (editorStore.selection == .screen ? .layout : .background)
    }
    /// The requested tool. Layout and programme audio expand in the current pane.
    @Binding var settingsPage: EditorSettingsPage?
    @State private var scrollPositions = AppScrollPositionMemory<EditorInspectorScrollContext>()
    /// The page "forward" returns to after going back to 全片设置.
    @State private var forwardPage: EditorSettingsPage?
    @State private var forwardClip: (id: UUID, page: EditorSettingsPage)?
    @State private var rowLocations = InspectorRowLocations()
    @State private var timelineIndex = EditorTimelineDerivedPresentationCache()
    @State private var inspectorMotion = InspectorMotion()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.editorStore === rhs.editorStore
                && lhs.mediaSession === rhs.mediaSession
                && lhs.playbackController === rhs.playbackController
                && lhs.selectedInspector == rhs.selectedInspector
                && lhs.isCameraSyncEditing == rhs.isCameraSyncEditing
                && lhs.settingsPage == rhs.settingsPage
                && lhs.showsClipCanvas == rhs.showsClipCanvas
                && lhs.visibleTimelineTracks == rhs.visibleTimelineTracks
                && lhs.isCropping == rhs.isCropping
                && lhs.cropDraft == rhs.cropDraft
                && lhs.contentWidth == rhs.contentWidth
                && lhs.contentHeight == rhs.contentHeight
                && lhs.canCollapse == rhs.canCollapse
        }
    }

    init(
        editorStore: EditorStore,
        mediaSession: EditorMediaSession,
        playbackController: EditorPlaybackController,
        selectedInspector: Binding<InspectorTab>,
        isCameraSyncEditing: Binding<Bool>,
        settingsPage: Binding<EditorSettingsPage?>,
        showsClipCanvas: Binding<Bool> = .constant(false),
        visibleTimelineTracks: Binding<EditorTimelineTrackVisibility>,
        isCropping: Bool,
        cropDraft: Binding<NormalizedCrop>,
        onMovement: @escaping (ZoomPaceMode) -> Void = { _ in },
        contentWidth: CGFloat = EditorInspectorSizing.defaultContentWidth,
        contentHeight: CGFloat = .infinity,
        canCollapse: Bool = false,
        onChooseWallpaper: @escaping () async -> BackgroundSource?,
        onError: @escaping (String) -> Void
    ) {
        self.editorStore = editorStore
        _timelinePreview = ObservedObject(wrappedValue: editorStore.timelinePreview)
        self.mediaSession = mediaSession
        self.playbackController = playbackController
        self.restingClock = playbackController.restingClock
        cursorAssets = CursorAssetLibrary.availableAssets
        _selectedInspector = selectedInspector
        _isCameraSyncEditing = isCameraSyncEditing
        _settingsPage = settingsPage
        _showsClipCanvas = showsClipCanvas
        _visibleTimelineTracks = visibleTimelineTracks
        self.isCropping = isCropping
        _cropDraft = cropDraft
        self.onMovement = onMovement
        self.contentWidth = EditorInspectorSizing.clampedContentWidth(contentWidth)
        self.contentHeight = contentHeight
        self.canCollapse = canCollapse
        self.onChooseWallpaper = onChooseWallpaper
        self.onError = onError
    }

    var playbackTime: TimeInterval { restingClock.time }

    private var inspectorTimelineMap: TimelineMap? {
        let sequence = editorStore.project.timeline.sourceSequence
        // The visible clips and the inspector must agree even while audio
        // preparation lags behind a reorder or a scene edit.
        return timelineIndex.timelineMap(sourceSequence: sequence, sourceDurations: mediaSession.sourceDurations)
            ?? mediaSession.mediaPlan?.timelineMap
    }

    var playheadSourcePosition: RecordingSourcePosition? {
        guard let map = inspectorTimelineMap else { return nil }
        return map.sourcePosition(atOutputTime: EditorPlaybackClockPolicy.frameLookupTime(playbackTime, duration: map.outputDuration))
    }
    var playheadSourceID: UUID? { playheadSourcePosition?.sourceID }
    var inspectedRecordingSourceID: UUID? {
        if case let .primarySegment(id) = editorStore.selection {
            switch editorStore.project.timeline.sourceSequence {
            case .fullRecording: return RecordingSource.primaryID
            case let .edited(segments):
                guard let segment = segments.first(where: { $0.id == id }), segment.media == nil else { return nil }
                return segment.resolvedSourceID
            }
        }
        return playheadSourceID
    }
    var inspectedInventories: EditorMediaInventories {
        inspectedRecordingSourceID.map { mediaSession.inventories(for: $0) } ?? .empty
    }
    var sourceInventory: MediaAssetInventory { inspectedInventories.source }
    var microphoneInventory: MediaAssetInventory { inspectedInventories.microphone }
    var sourcePixelSize: CGSize {
        if isCropping { return editorStore.cropSession.sourceSize }
        return inspectedRecordingSourceID.flatMap { mediaSession.sourceDisplaySize(for: $0) } ?? mediaSession.primarySourceDisplaySize
    }
    var timelineDuration: TimeInterval { mediaSession.outputDuration }
    var sourceHasAudio: Bool { sourceInventory.hasAudio }
    var microphoneHasAudio: Bool { microphoneInventory.hasAudio }
    /// Whole-video pages describe the programme, not the clip under the
    /// playhead: an inserted clip has no recording source, but the project
    /// still owns every camera, microphone and pointer track it recorded.
    var projectHasSystemAudio: Bool { mediaSession.hasSystemAudio }
    var projectHasMicrophoneAudio: Bool { mediaSession.hasMicrophoneAudio }
    var projectHasCameraVideo: Bool { mediaSession.hasCameraVideo }
    var projectHasPointerEvents: Bool {
        editorStore.project.sources.contains { $0.media.pointerEvents != nil }
    }

    /// A clip's own page is the clip, not whichever tool was last used: the
    /// rail tool only owns the panel once a settings page has been pushed
    /// under that clip (声音 then still scopes itself to the clip).
    private var primarySelectionKeepsInspectorTask: Bool {
        guard case .primarySegment = editorStore.selection, settingsPage != nil else { return false }
        return selectedInspector != .frame
    }

    private func header(for tab: InspectorTab) -> (title: String, scope: String?) {
        if tab == .audio,
           case let .primarySegment(id) = editorStore.selection,
           let context = primarySegmentContext(id: id) {
            return ("声音", String(format: appLocalized("第 %lld 段"), context.index + 1))
        }
        return switch tab {
        case .frame: ("画面", nil)
        case .opening: ("开场", "全片")
        case .zoom: ("运镜", "缩放")
        case .cursor: ("光标", sceneScopeLabel ?? "全片")
        case .camera: ("摄像头", sceneScopeLabel ?? "全片基础布局")
        case .audio: ("声音", "全片")
        }
    }

    /// Appearance edits land on one occurrence. The header must say so
    /// instead of claiming the whole programme.
    var sceneScopeLabel: String? {
        guard let id = sceneEditingCandidateID else { return nil }
        if case let .edited(segments) = editorStore.previewProject.timeline.sourceSequence,
           let index = segments.firstIndex(where: { $0.id == id }) {
            return String(format: appLocalized("第 %lld 段"), Int64(index + 1))
        }
        return nil
    }

    /// The clip whose framing no longer follows its recording, for the pages
    /// a crop is visible on. Separate from the appearance scope: a clip can be
    /// framed on its own without carrying an appearance override.
    var segmentCropScopeID: UUID? {
        guard !isCropping, !isGroupSelection else { return nil }
        let candidate: UUID?
        if case let .primarySegment(selected) = editorStore.selection {
            candidate = selected
        } else {
            candidate = editorStore.previewProject.timeline.recordingSegment(atOutputTime: playbackTime)?.id
        }
        guard let candidate,
              editorStore.previewProject.timeline.recordingSegment(id: candidate)?.crop != nil else { return nil }
        if stackLevel == .settings, let page = settingsPage, page == .sound || page == .opening || page == .motion || page == .screenEffects { return nil }
        if stackLevel == .object, selectedInspector == .audio || selectedInspector == .opening { return nil }
        return candidate
    }

    /// Which clip the appearance controls are routed to while the page
    /// itself still presents as whole-video.
    var sceneScopeContextSegmentID: UUID? {
        guard !isCropping, !isGroupSelection, let id = sceneEditingCandidateID else { return nil }
        switch stackLevel {
        case .overview:
            return id
        case .settings:
            guard let page = settingsPage, page != .sound, page != .opening, page != .motion else { return nil }
            if page == .screenEffects, defaultEffectTarget == .programme { return nil }
            return id
        case .object:
            guard case .primarySegment = editorStore.selection else { return nil }
            return id
        }
    }

    /// The hint for edits routed through the playhead is local to this panel.
    var sceneEditingMarkerTarget: UUID? {
        guard let id = sceneScopeContextSegmentID else { return nil }
        if case let .primarySegment(selected) = editorStore.selection, selected == id { return nil }
        return id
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

    var body: some View {
        inspector
        .onChange(of: sceneEditingCandidateID, initial: true) { _, id in
            if editorStore.interaction == nil, editorStore.sceneEditingSegmentID != id {
                editorStore.sceneEditingSegmentID = id
            }
        }
        .onChange(of: editorStore.interaction == nil) { _, finished in
            if finished, editorStore.sceneEditingSegmentID != sceneEditingCandidateID {
                editorStore.sceneEditingSegmentID = sceneEditingCandidateID
            }
        }
        .onChange(of: editorStore.keyboardInspectorRevealID, initial: true) { _, _ in
            if case .keyboard = editorStore.selection { expandedPanels.insert(.keyboard) }
        }
        .onChange(of: editorStore.selection) { _, _ in
            rowLocations.tapped = nil
            if case .keyboard = editorStore.selection { expandedPanels.insert(.keyboard) }
            // Stay on Effects when comparing neighbouring shots. Return to
            // framing after leaving the motion tool or picking an overlay.
            if !shotPages.contains(shotPage) { shotPage = .framing }
        }
    }

    /// The 画面 page's own controls show (as opposed to an object page).
    private var showsFrameInspectorNavigation: Bool {
        guard selectedInspector == .frame, !isCropping else { return false }
        switch editorStore.selection {
        case .canvas, .screen, .keyboard, nil:
            return true
        case .primarySegment:
            return stackLevel == .settings
        default:
            return false
        }
    }

    /// A short material browser keeps its fixed blur control while making
    /// room for the thumbnails. Other inspector tasks keep their spacing.
    var usesCompactBackgroundLayout: Bool {
        showsFrameInspectorNavigation && selectedFrameInspectorTab == .background
            && contentHeight < 340
    }

    /// Keep the selected clip's context visible without pushing its audio
    /// controls out of a short inspector. Other audio scopes keep their layout.
    var usesCompactSelectedAudioLayout: Bool {
        guard selectedInspector == .audio, !isCropping, contentHeight < 340,
              case .primarySegment = editorStore.selection else { return false }
        return true
    }

    // Track selection can request the same mixer as the footer. Only a
    // clip needs its own sound editor and edit commands.
    private var inlineSoundRequest: Bool {
        guard settingsPage == .sound, case .audio = editorStore.selection else { return false }
        return projectHasSystemAudio || projectHasMicrophoneAudio
    }

    private var requestedDetail: EditorSettingsPage? {
        inlineSoundRequest || settingsPage == .layout ? nil : settingsPage
    }

    /// Which level of the stack is showing. Objects selected on the canvas or
    /// timeline always win; otherwise a pushed settings page, else the overview.
    var stackLevel: EditorInspectorStackLevel {
        if isCropping { return .object }
        if isGroupSelection { return .object }
        switch editorStore.selection {
        case .canvas, .screen, .keyboard, nil, .cursor, .camera, .audio, .zoomTrack, .screenMotionTrack:
            return requestedDetail == nil ? .overview : .settings
        // Switching between clip and canvas keeps the selected occurrence.
        // A pushed detail returns to the same pane and scroll position.
        case .primarySegment:
            return requestedDetail == nil ? .object : .settings
        default:
            return .object
        }
    }

    var inspector: some View {
        EditorInspectorNavigation(
            page: stackLevel == .settings ? settingsPage : nil,
            forward: forwardDestination,
            canGoBack: stackLevel != .overview && !isCropping,
            keepOverview: !returnsToSegment && (stackLevel == .overview || stackLevel == .settings),
            segmentID: navigationSegmentID,
            motion: inspectorMotion, locations: rowLocations,
            onBack: goBack, onForward: goForward
        ) { page in
            navigationSurface(page)
        }
        .frame(width: contentWidth)
        .background {
            Button("", action: goBack).keyboardShortcut("[", modifiers: .command).hidden()
            Button("", action: goForward).keyboardShortcut("]", modifiers: .command).hidden()
        }
    }

    private var navigationSegmentID: UUID? {
        guard !isCropping, !isGroupSelection, case let .primarySegment(id) = editorStore.selection else { return nil }
        return id
    }

    private var returnsToSegment: Bool { navigationSegmentID != nil }

    private var offersClipPanes: Bool {
        stackLevel == .object && returnsToSegment && MotionElementEditor.shared.selected.isEmpty
    }

    private var presentsClipCanvas: Bool { offersClipPanes && showsClipCanvas }

    /// Previewing the destination of a gesture must not write to the editor.
    /// The interactive surface keeps the real bindings, including undo and
    /// scope. Only an inactive surface needs a projected navigation state.
    private func navigationSurface(_ page: EditorSettingsPage?) -> some View {
        var layer = self
        if page != requestedDetail, stackLevel != .object || returnsToSegment {
            layer._settingsPage = .constant(page)
        }
        if let page, page.tab != selectedInspector {
            layer._selectedInspector = .constant(page.tab)
        }
        return layer.inspectorSurface
    }

    private var inspectorSurface: some View {
        VStack(spacing: 0) {
            inspectorStackHeader
                .background(InspectorDragSpace(motion: inspectorMotion))
            if !shotPages.isEmpty {
                EditorSegmentedControl(options: shotPages, title: { $0.rawValue }, selection: $shotPage)
                    .padding(.horizontal, EditorInterfaceSpacing.inspectorInset)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("editor.motion.pages")
            }
            GeometryReader { viewport in
                AppKeyboardFocusScrollView(savedPosition: scrollPositions.position(for: inspectorScrollContext)) {
                    VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
                        if stackLevel == .overview || presentsClipCanvas {
                            canvasOverview
                                .id(inspectorScrollContext)
                        } else if isGroupSelection {
                            EditorGroupInspector(editorStore: editorStore, items: editorStore.groupSelection,
                                                 onChooseWallpaper: onChooseWallpaper)
                        } else {
                            if stackLevel == .settings {
                                if let id = sceneScopeContextSegmentID { sceneScopeContext(id) }
                                else if let id = segmentCropScopeID { segmentCropScopeNote(id) }
                            }
                            inspectorContent
                                .id(inspectorScrollContext)
                        }
                    }
                    .padding(.horizontal, EditorInterfaceSpacing.inspectorInset)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .topLeading)
                    .background(InspectorDragSpace(motion: inspectorMotion))
                    .coordinateSpace(name: "inspector.scroll")
                }
                .scrollIndicators(.hidden)
            }
            .modifier(InspectorControlsReveal(motion: inspectorMotion, enabled: stackLevel == .settings))
            if showsBackgroundFooter {
                backgroundBlurSection
                    .padding(.horizontal, EditorInterfaceSpacing.inspectorInset)
                    .padding(.top, 4)
                    .padding(.bottom, 16)
            }
        }
    }

    /// Keep the overview light. The background browser lives on its own
    /// page so opening the inspector doesn't load the wallpaper collection.
    private var canvasOverview: some View {
        let id = sceneScopeContextSegmentID
        let project = editorStore.previewProject
        let tools = id.flatMap { project.timeline.recordingSegment(id: $0) }
            .map { EditorClipCanvasTools(segment: $0, project: project) }
        return VStack(alignment: .leading, spacing: 0) {
            if let id {
                sceneScopeContext(id, label: presentsClipCanvas ? nil : sceneScopeLabel)
                    .padding(.top, 5)
            } else if let id = segmentCropScopeID {
                segmentCropScopeNote(id)
            }
            if tools?.offersFrameChoice == true, let id {
                EditorSegmentedControl(
                    options: [false, true],
                    title: { $0 ? "套用画面样式" : "全屏" },
                    optionHelp: { $0 ? "和录屏一样显示在背景上，带边距、圆角和阴影。"
                                     : "铺满整个画面，不带背景和边框，适合开场、标题和黑场。" },
                    selection: Binding(
                        get: { insertedUsesFrameStyle(id) },
                        set: { editorStore.setInsertedSegmentUsesFrameStyle(id, $0) }
                    )
                )
            }
            appearanceRows(tools)
        }
    }

    private func appearanceRows(_ tools: EditorClipCanvasTools?) -> some View {
        let canvas = screenAppearanceCanvas
        let framed = tools?.hasFrame ?? true
        return VStack(alignment: .leading, spacing: 1) {
            if framed { detailRow(.background, value: backgroundSummary) }
            CanvasFrameTools(canvas: canvas, showsFrame: framed, locations: rowLocations,
                             open: openSettingsPage, request: $settingsPage, expandedPanels: $expandedPanels,
                             resetPlacement: resetMaterialPlacement) {
                layoutControls(framed: framed)
            }
            groupSeparator
            if tools?.hasPointer ?? projectHasPointerEvents { detailRow(.cursor, value: cursorSummary) }
            if tools?.hasCamera ?? projectHasCameraVideo { detailRow(.camera, value: cameraSummary) }
            detailRow(.motion, value: motionSummary)
            detailRow(.screenEffects, value: screenEffectSummary)
            if stackLevel == .overview {
                groupSeparator
                InspectorProgrammeLinks(
                    audio: programmeAudioSummary,
                    opening: openingSummary, request: $settingsPage, expandedPanels: $expandedPanels,
                    keyboard: keyboardSummary, keyboardRevealID: editorStore.keyboardInspectorRevealID,
                    onToggleKeyboard: { expanded in
                        if mediaSession.mediaPlan?.pointer.hasKeyboardActivity(edits: editorStore.project.timeline.keyboardEdits) == true {
                            editorStore.showsKeyboardTrack = expanded
                        }
                    },
                    keyboardRows: { keyboardHintControls },
                    audioRows: { programmeAudioRows() }, openingRows: { programmeOpeningRows }
                )
            }
        }
        .padding(.top, 9)
    }

    private var groupSeparator: some View {
        Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.vertical, 11)
    }

    private func detailRow(_ page: EditorSettingsPage, value: String) -> some View {
        InspectorDetailRow(page: page, value: value, locations: rowLocations, open: openSettingsPage)
    }

    /// The same scope stays on the same baseline while opening a setting.
    /// Sound on a selected clip has its own routing, separate from appearance.
    private var headerScope: String? {
        guard stackLevel == .settings else { return nil }
        if settingsPage == .motion || settingsPage == .screenEffects { return nil }
        if sceneScopeContextSegmentID != nil {
            return String(format: appLocalized("画面 · %@"), sceneScopeLabel ?? appLocalized("当前片段"))
        }
        if settingsPage == .sound, case .primarySegment = editorStore.selection {
            return sceneScopeLabel ?? appLocalized("当前片段")
        }
        return appLocalized("全片")
    }

    private var showsScreenEffectComparison: Bool {
        if stackLevel == .settings { return settingsPage == .screenEffects }
        guard stackLevel == .object, !isGroupSelection, !isCropping else { return false }
        if case .screenEffect = editorStore.selection { return true }
        return shotPage == .effects && shotPages.contains(.effects)
    }

    private var inspectorStackHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                if let back = inspectorBack {
                    Button(action: back.action) {
                        AppLineIcon(kind: .chevronLeft, size: 15)
                            .frame(width: 26, height: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .accessibilityIdentifier(back.identifier)
                    .accessibilityLabel(back.help)
                    .help(back.help)
                    .padding(.leading, -6)
                    .modifier(InspectorBackPosition(motion: inspectorMotion, enabled: stackLevel == .settings))
                    .transition(.opacity)
                }
                if stackLevel == .object, !isCropping, !isGroupSelection, let parent = breadcrumbParent {
                    Button(action: parent.action) {
                        Text(appLocalized(parent.title))
                            .font(.appUI(size: 12.5, weight: .medium))
                            .foregroundStyle(EditorTheme.secondaryText)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .frame(height: 26)
                    }
                    .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 6))
                    .padding(.horizontal, -5)
                    AppLineIcon(kind: .chevron, size: 11).foregroundStyle(EditorTheme.tertiaryText)
                }
                Text(appLocalized(stackTitle))
                    .contentTransition(.identity)
                    .font(.appUI(size: 15, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .modifier(InspectorMovingTitle(motion: inspectorMotion, enabled: stackLevel == .settings))
                Spacer(minLength: 0)
                if showsScreenEffectComparison {
                    screenEffectComparisonButton
                } else if offersClipPanes {
                    EditorSegmentedControl(
                        options: [false, true], title: { $0 ? "画布" : "片段" },
                        selection: $showsClipCanvas
                    )
                    .frame(width: 112)
                    .accessibilityIdentifier("editor.inspector.clipPanes")
                } else if let scope = headerScope {
                    Text(scope)
                        .font(.appUI(size: 12, weight: .medium))
                        .foregroundStyle(EditorTheme.focus)
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(EditorTheme.focus.opacity(0.085), in: RoundedRectangle(cornerRadius: 6))
                        .layoutPriority(1)
                        .accessibilityIdentifier("editor.settings.scope")
                }
            }
            .frame(minHeight: 26)
            if let subtitle = stackSubtitle {
                Text(appLocalized(subtitle))
                    .font(.appUI(size: 12.5))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(.trailing, canCollapse ? 32 : 0)
        .padding(.horizontal, EditorInterfaceSpacing.inspectorInset)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(EditorTheme.hairline).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(appLocalized(stackTitle))
    }

    /// The same back target is available in every tool. A page opened
    /// from one clip returns to that clip before leaving its scope.
    private var inspectorBack: (help: String, identifier: String, action: () -> Void)? {
        guard stackLevel != .overview, !isCropping else { return nil }
        if returnsToSegment && requestedDetail != nil {
            return (appLocalized("返回这一段（⌘[）"), "editor.segment.back", {
                MotionElementEditor.shared.selected = []
                closeSettingsPage()
            })
        }
        return (appLocalized("返回设置（⌘[）"), "editor.settings.back", goToOverview)
    }

    /// The middle crumb: the clip an element belongs to, or the settings
    /// page a clip belongs to (运镜 for zooms and 3D moves).
    private var breadcrumbParent: (title: String, action: () -> Void)? {
        if MotionElementEditor.shared.target != nil, !MotionElementEditor.shared.selected.isEmpty {
            let clip = editorStore.selection
            return (inspectorHeader.title, { [editorStore] in
                MotionElementEditor.shared.selected = []
                editorStore.selection = clip
            })
        }
        switch editorStore.selection {
        case .screenEffect:
            return ("画布", { editorStore.selection = .canvas; openSettingsPage(.screenEffects) })
        case .zoom:
            return ("运镜", { editorStore.selection = .zoomTrack })
        case .screenMotion:
            return ("运镜", { editorStore.selection = .screenMotionTrack })
        case .cameraMotion:
            return ("摄像头", { openSettingsPage(.camera) })
        default:
            return nil
        }
    }

    private var isGroupSelection: Bool { editorStore.groupSelection.count >= 2 }

    private var stackTitle: String {
        if isGroupSelection {
            return EditorGroupInspector.title(for: editorStore.groupSelection, timeline: editorStore.previewProject.timeline)
        }
        switch stackLevel {
        case .overview: return "画布"
        case .settings: return settingsPage?.title ?? inspectorHeader.title
        case .object:
            if MotionElementEditor.shared.target != nil, let id = MotionElementEditor.shared.selected.first {
                return MotionElementEditor.shared.elements.first { $0.id == id }?.name ?? "元素"
            }
            if !isCropping {
                switch editorStore.selection {
                case .zoom:
                    guard let index = selectedZoomAnimationIndex else { return "缩放片段" }
                    return String(format: appLocalized("缩放动画 %d"), index + 1)
                case let .screenMotion(id):
                    let clips = editorStore.previewProject.timeline.screenMotionClips
                    guard let index = clips.firstIndex(where: { $0.id == id }) else { return "屏幕 3D 片段" }
                    return String(format: appLocalized("屏幕 3D %d"), index + 1)
                case let .cameraMotion(id):
                    let clips = editorStore.previewProject.timeline.cameraMotionClips
                    guard let index = clips.firstIndex(where: { $0.id == id }) else { return "运动片段" }
                    return String(format: appLocalized("摄像运动 %d"), index + 1)
                default: break
                }
            }
            return inspectorHeader.title
        }
    }

    private var stackSubtitle: String? {
        if isGroupSelection { return "值不同的显示 —" }
        guard stackLevel == .object, !isCropping else { return nil }
        // A filename disambiguates similar layers. Labels such as “selected
        // subtitle” only repeat the title and displace the actual controls.
        switch editorStore.selection {
        case .videoClip: return inspectorHeader.scope
        case let .primarySegment(id): return editorStore.project.timeline.recordingSegment(id: id)?.media?.timelineLabel
        default: return nil
        }
    }

    func openSettingsPage(_ page: EditorSettingsPage) {
        settingsPage = page
        selectedInspector = page.tab
    }

    func goToOverview() {
        // Remember where we were so "forward" can come back to it.
        if stackLevel != .overview {
            let destination = requestedDetail ?? EditorSettingsPage.page(for: selectedInspector, frame: selectedFrameInspectorTab)
            forwardPage = destination == .layout ? nil : destination
        }
        settingsPage = nil
        if editorStore.selection != .canvas { editorStore.selection = .canvas }
    }

    /// Leaves a clip's settings page without leaving the clip.
    func closeSettingsPage() {
        if case let .primarySegment(id) = editorStore.selection, let settingsPage {
            forwardClip = (id, settingsPage)
        }
        settingsPage = nil
    }

    /// Back: a clip's page returns to that clip, everything else to 全片设置.
    func goBack() {
        guard stackLevel != .overview, !isCropping else { return }
        if case .screenEffect = editorStore.selection {
            editorStore.selection = .canvas
            openSettingsPage(.screenEffects)
            return
        }
        if case .primarySegment = editorStore.selection, requestedDetail != nil {
            closeSettingsPage()
            return
        }
        goToOverview()
    }

    private var forwardDestination: EditorSettingsPage? {
        if stackLevel == .overview { return forwardPage }
        guard returnsToSegment, settingsPage == nil,
              case let .primarySegment(id) = editorStore.selection,
              let forwardClip, forwardClip.id == id else { return nil }
        return forwardClip.page
    }

    func goForward() {
        guard let page = forwardDestination else { return }
        if returnsToSegment { forwardClip = nil } else { forwardPage = nil }
        openSettingsPage(page)
    }

    private var showsBackgroundFooter: Bool {
        stackLevel == .settings && settingsPage == .background
            && editorStore.sceneEditingPreviewProject.canvas.backgroundSource.usesWallpaperMedia
    }

    var inspectorHeader: (title: String, scope: String?) {
        if isCropping {
            let name = editorStore.cropSession.sourceID.map { RecordingSourcePresentation.name($0, in: editorStore.project) }
                ?? editorStore.cropSession.segmentID.flatMap { editorStore.project.timeline.recordingSegment(id: $0)?.media?.name } ?? ""
            return (String(format: appLocalized("裁切 · %@"), name), nil)
        }
        if primarySelectionKeepsInspectorTask {
            return header(for: selectedInspector)
        }
        if selectedInspector == .opening,
           editorStore.selection == .canvas || editorStore.selection == nil {
            return ("开场", "全片")
        }
        switch editorStore.selection {
        case .canvas, .keyboard:
            return ("画面", sceneScopeLabel ?? "全片")
        case .screen:
            return ("屏幕", sceneScopeLabel ?? "全片")
        case let .primarySegment(id):
            guard let clip = primarySegmentContext(id: id) else { return ("片段", nil) }
            if clip.segment.media?.isDesignedTitle == true { return ("标题", "动态标题") }
            return (String(format: appLocalized("第 %lld 段"), Int64(clip.index + 1)), nil)
        case .zoomTrack:
            return ("运镜", "缩放")
        case .zoom:
            return ("运镜", "缩放片段")
        case .screenMotionTrack:
            return ("运镜", "屏幕 3D")
        case .screenMotion:
            return ("运镜", "屏幕 3D 片段")
        case .cursor:
            return ("光标", sceneScopeLabel ?? "全片")
        case .camera:
            return ("摄像头", sceneScopeLabel ?? "全片")
        case .cameraMotion:
            return ("摄像头", "运动片段")
        case .audio:
            return ("声音", "全片")
        case .crop:
            return ("裁切", "屏幕素材")
        case .screenEffect:
            return ("画面效果", "选区")
        case let .mosaic(id):
            let style = editorStore.previewProject.timeline.mosaicClips.first(where: { $0.id == id })?.style
            return (style.map { $0 == .spotlight ? "突出" : "柔化" } ?? "区域效果", "选中区域")
        case let .sticker(id):
            let sticker = editorStore.previewProject.timeline.stickerClips.first(where: { $0.id == id })
            if sticker?.titleCard != nil { return ("标题", "选中文字") }
            return ("贴图", sticker?.design == nil ? "选中图片" : "标注")
        case let .animation(id):
            if editorStore.previewProject.timeline.animationClips.first(where: { $0.id == id })?.isDesignedTitle == true {
                return ("标题", "动态标题")
            }
            return ("动效", "选中动效")
        case .audioClip:
            return ("音乐与音效", "选中片段")
        case .subtitle:
            return ("字幕", "当前字幕")
        case let .videoClip(id):
            let clip = editorStore.previewProject.timeline.videoClips.first { $0.id == id }
            return ("叠加视频", clip.map { video in
                video.recordingSourceID.map { RecordingSourcePresentation.name($0, in: editorStore.previewProject) }
                    ?? URL(fileURLWithPath: video.sourcePath).lastPathComponent
            })
        case nil:
            return (selectedInspector.localizedLabel, nil)
        }
    }

    private var inspectorScrollContext: EditorInspectorScrollContext {
        if !shotPages.isEmpty { return .shot(motionInspectorMode, shotPage) }
        if stackLevel == .overview { return .overview }
        if stackLevel == .settings, let settingsPage { return .settings(settingsPage) }
        if presentsClipCanvas { return .clipCanvas }
        if isCropping { return .crop }
        if primarySelectionKeepsInspectorTask {
            return .tab(selectedInspector)
        }
        if selectedInspector == .opening,
           editorStore.selection == .canvas || editorStore.selection == nil {
            return .tab(selectedInspector)
        }
        guard let selection = editorStore.selection else {
            return selectedInspector == .frame
                ? .frameTab(selectedFrameInspectorTab)
                : .tab(selectedInspector)
        }
        if selectedInspector == .frame,
           selection == .canvas || selection == .screen || stackLevel == .settings {
            return .frameTab(selectedFrameInspectorTab)
        }
        let kind: EditorInspectorSelectionKind = switch selection {
        case .canvas, .keyboard: .canvas
        case .screen: .screen
        case .primarySegment: .primarySegment
        case .crop: .crop
        case .zoomTrack: .zoomTrack
        case .zoom: .zoom
        case .screenMotionTrack: .screenMotionTrack
        case .screenMotion: .screenMotion
        case .cursor: .cursor
        case .camera: .camera
        case .cameraMotion: .cameraMotion
        case .audio: .audio
        case .screenEffect: .screenEffect
        case .mosaic: .mosaic
        case .sticker: .sticker
        case .animation: .animation
        case .audioClip: .audioClip
        case .subtitle: .subtitle
        case .videoClip: .videoClip
        }
        return .selection(kind)
    }

    @ViewBuilder
    var inspectorContent: some View {
        if isCropping {
            cropInspector
        } else if case .screenEffect(let id) = editorStore.selection {
            screenEffectControls(.range(id))
        } else if stackLevel == .settings, settingsPage == .screenEffects {
            screenEffectControls(defaultEffectTarget)
        } else if case .mosaic = editorStore.selection {
            overlayInspector
        } else if case .sticker = editorStore.selection {
            overlayInspector
        } else if case let .animation(id) = editorStore.selection {
            EditorAnimationInspector(editorStore: editorStore, clipID: id)
        } else if case let .audioClip(id) = editorStore.selection {
            EditorAudioClipInspector(editorStore: editorStore, clipID: id)
        } else if case let .subtitle(id) = editorStore.selection {
            EditorSubtitleInspector(editorStore: editorStore, selectedID: id)
        } else if case let .videoClip(id) = editorStore.selection {
            let project = editorStore.previewProject
            if let clip = project.timeline.videoClips.first(where: { $0.id == id }) {
                let time = clip.timing.contains(playbackTime) ? playbackTime : clip.timing.startTime
                let source = project.source(mediaSession.sourceID(at: time) ?? RecordingSource.primaryID)
                let cameraOnly = (source?.capture.source ?? project.capture.source) == .cameraOnly
                let aspect = EditorWorkspaceGeometry.aspectRatio(canvas: project.canvas,
                    sourceSize: mediaSession.canvasSourceSize(for: project))
                let cameraAbove: Bool = switch clip.cameraMode {
                case .pictureInPicture: true
                case .videoInFront, .hidden: false
                case .original, .automatic:
                    cameraLayerScene(at: time).map { $0.cameraHitLayer > Double(clip.layerIndex) * 4 } ?? !cameraOnly
                }
                EditorVideoClipInspector(editorStore: editorStore, clipID: id,
                    hasCamera: project.timeline.insertedMedia(atOutputTime: time) == nil && (cameraOnly || source?.media.camera != nil),
                    cameraAboveVideo: cameraAbove, canvasAspect: aspect)
            }
        } else if case let .primarySegment(id) = editorStore.selection,
                  stackLevel == .object {
            primarySegmentInspector(id: id)
        } else {
            switch selectedInspector {
        case .frame:
            frameInspector
        case .opening:
            openingInspector
        case .zoom:
            motionInspector
        case .cursor:
            cursorInspector
        case .camera:
            cameraInspector
        case .audio:
            audioInspector
            }
        }
    }

    /// The canvas keeps the adjustments used across tasks. Each pushed
    /// page contains only the tools unique to that task.
    @ViewBuilder
    var frameInspector: some View {
        VStack(alignment: .leading, spacing: EditorInterfaceSpacing.sectionGap) {
            if !usesCompactBackgroundLayout && selectedFrameInspectorTab != .layout {
                let canvasSourceSize = mediaSession.canvasSourceSize(for: editorStore.previewProject)
                EditorWallpaperAwareFramePreview(
                    canvas: screenAppearanceCanvas,
                    wallpaperSource: editorStore.sceneEditingPreviewProject.canvas.backgroundSource,
                    screenImage: playbackController.pausedScreenImage,
                    usesFrameStyle: inspectorUsesFrameStyle,
                    isMainTrackImage: sceneEditingCandidateID.flatMap {
                        editorStore.previewProject.timeline.recordingSegment(id: $0)?.media?.imagePath
                    } != nil,
                    sourceAspectRatio: Double(sourcePixelSize.width / max(sourcePixelSize.height, 1)),
                    canvasAspectRatio: screenAppearanceCanvas.resolvedFixedAspectRatio
                        ?? Double(canvasSourceSize.width / max(canvasSourceSize.height, 1))
                )
            }
            switch selectedFrameInspectorTab {
            case .background:
                VStack(alignment: .leading, spacing: 14) {
                    EditorBackgroundInspector(
                        editorStore: editorStore,
                        systemWallpaperCatalog: SystemWallpaperCatalog.shared,
                        onChooseWallpaper: onChooseWallpaper,
                        onError: onError,
                        usesCompactLayout: usesCompactBackgroundLayout
                    )
                    if !showsFrameInspectorNavigation { backgroundBlurSection }
                }
            case .layout:
                layoutControls(framed: inspectorUsesFrameStyle)
            case .mockup:
                screenMockupSection
            }
        }
    }

    private var openingSwitch: some View {
        EditorToggle(
            isOn: openingBinding(
                \.isEnabled,
                actionName: editorStore.previewProject.openingSequence.isEnabled ? "关闭全局开场" : "启用全局开场"
            ),
            title: "启用开场"
        )
        .frame(minHeight: EditorPropertyRowMetrics.height)
    }

    private var openingPresets: some View {
        let preset = editorStore.previewProject.openingSequence.preset
        let selection = openingBinding(\.preset, actionName: "更换开场方式")
        let title = openingBinding(\.headline, actionName: "修改开场标题")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(OpeningSequencePreset.gallery) { option in
                    EditorOpeningChoice(preset: option, selected: option == preset) {
                        selection.wrappedValue = option
                    }
                }
            }
            .accessibilityLabel(appLocalized("开场方式"))
            if preset == .headline {
                TextField(appLocalized("写一句开场标题"), text: Binding(
                    get: { title.wrappedValue ?? "" },
                    set: { title.wrappedValue = String($0.prefix(32)) }
                ))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(appLocalized("开场标题"))
                if (title.wrappedValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(appLocalized("标题留空时使用聚光效果"))
                        .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                }
            } else if !preset.isEditorial {
                Text(appLocalized(preset.rawValue)).font(EditorTypography.helper)
            }
        }
    }

    private var openingDuration: some View {
        HStack(spacing: 8) {
            sliderRow(
                "总时长", label: "时长",
                value: openingBinding(\.duration, actionName: "调整开场总时长"),
                resetValue: OpeningSequence().duration,
                range: 0.4...8, interactionScope: .project, format: .seconds
            )
            previewOpening.labelStyle(.iconOnly).help(appLocalized("预览开场"))
        }
    }

    private var previewOpening: some View {
        Button {
            playbackController.seek(to: 0, pausing: true, resumeAfterCompletion: true)
        } label: {
            EditorSymbolLabel("预览开场", systemImage: "play.fill")
                .font(EditorTypography.helper)
                .foregroundStyle(EditorTheme.focus)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!playbackController.canPlay)
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private var programmeOpeningRows: some View {
        let enabled = editorStore.previewProject.openingSequence.isEnabled
        return VStack(spacing: 6) {
            HStack(spacing: 12) {
                openingSwitch
                InspectorPageButton(page: .opening, value: openingSummary, locations: rowLocations, open: openSettingsPage) {
                    HStack(spacing: 4) {
                        Text(appLocalized("调整开场")).font(EditorTypography.controlLabel)
                        AppLineIcon(kind: .chevron, size: 11)
                    }
                    .foregroundStyle(EditorTheme.focus)
                    .padding(.horizontal, 5).frame(minHeight: 28)
                }
                .fixedSize()
                .accessibilityLabel(appLocalized("调整开场"))
            }
            if enabled {
                openingPresets
                openingDuration
            }
        }
    }

    var openingInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            openingSequenceSection
        }
    }

    var openingSequenceSection: some View {
        let sequence = editorStore.previewProject.openingSequence
        // Same rule the renderer uses: the roster belongs to the recording the
        // programme opens on, not to any camera anywhere in the project.
        let hasOpeningCamera = editorStore.previewProject.openingDeclaresCamera
            && !editorStore.sceneEditingPreviewProject.camera.isHidden
        let hasOpeningSticker = editorStore.previewProject.timeline.stickerClips.contains {
            $0.timing.startTime <= 0.000_1 && $0.timing.endTime > 0.000_1
        }
        let availableElements = sequence.availableElements(
            hasCamera: hasOpeningCamera, hasOpeningSticker: hasOpeningSticker
        )
        let participants = sequence.participatingElements(
            hasCamera: hasOpeningCamera, hasOpeningSticker: hasOpeningSticker
        )
        return EditorInspectorSection("全局开场", icon: .opening, showsTitle: false) {
            EditorOpeningStage(
                sequence: sequence,
                mediaSession: mediaSession,
                elements: availableElements,
                isPaused: playbackController.isPlaying || editorStore.interaction != nil,
                height: 146
            )

            openingSwitch

            if sequence.isEnabled {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("方式")
                            .font(EditorTypography.controlLabel)
                            .foregroundStyle(EditorTheme.primaryText)
                        openingPresets
                    }

                    if sequence.preset.isEditorial {
                        openingDuration
                    } else {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("节奏")
                                .font(EditorTypography.controlLabel)
                                .foregroundStyle(EditorTheme.primaryText)
                            EditorSegmentedControl(
                                options: ElementMotionCurve.allCases,
                                title: { $0.editorTitle },
                                icon: { $0.editorSymbol },
                                selection: openingBinding(
                                    \.motionCurve,
                                    actionName: "调整开场节奏"
                                )
                            )
                        }

                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("时序")
                                    .font(EditorTypography.controlLabel)
                                    .foregroundStyle(EditorTheme.primaryText)
                                Spacer()
                                previewOpening
                            }
                            EditorOpeningTimeline(
                                editorStore: editorStore,
                                sequence: sequence,
                                elements: participants,
                                stagger: openingBinding(\.stagger, actionName: "调整开场元素间隔"),
                                duration: openingBinding(\.duration, actionName: "调整开场总时长"),
                                title: { $0.rawValue },
                                icon: openingElementIcon,
                                onError: onError
                            )
                        }

                        EditorDisclosure(
                            "数值"
                        ) {
                            VStack(spacing: 6) {
                                sliderRow(
                                    "总时长",
                                    value: openingBinding(\.duration, actionName: "调整开场总时长"),
                                    resetValue: OpeningSequence().duration,
                                    range: 0.4...8,
                                    interactionScope: .project,
                                    format: .seconds
                                )
                                if participants.count > 1 {
                                    sliderRow(
                                        "元素间隔",
                                        value: openingBinding(\.stagger, actionName: "调整开场元素间隔"),
                                        resetValue: OpeningSequence().stagger,
                                        range: 0...sequence.maximumStagger(
                                            for: sequence.includedElements.count
                                        ),
                                        interactionScope: .project,
                                        format: .seconds
                                    )
                                } else if participants.isEmpty {
                                    Text("无参与元素")
                                        .font(EditorTypography.helper)
                                        .foregroundStyle(EditorTheme.secondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }

                        EditorDisclosure(
                            "元素与顺序",
                            icon: "list.number"
                        ) {
                            VStack(spacing: 7) {
                                ForEach(sequence.elementOrder, id: \.self) { element in
                                    openingElementRow(
                                        element,
                                        order: sequence.elementOrder
                                    )
                                }
                            }
                            .padding(.top, 10)
                        }
                    }
                }
                .transition(.editorSwap(edge: .top))
            }
        }
        .animation(SpringMotion.settle, value: editorStore.previewProject.openingSequence.isEnabled)
    }

    func openingElementRow(
        _ element: OpeningSequenceElement,
        order: [OpeningSequenceElement]
    ) -> some View {
        let index = order.firstIndex(of: element) ?? 0
        return HStack(spacing: 7) {
            Text("\(index + 1)")
                .font(.appUI(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(EditorTheme.chrome(0.45))
                .frame(width: 18, height: 18)
                .background(EditorTheme.chrome(0.055), in: Circle())
            EditorSymbolLabel(appLocalized(element.rawValue), systemImage: openingElementIcon(element))
                .font(.appUI(size: 11, weight: .medium))
                .foregroundStyle(EditorTheme.chrome(0.78))
            Spacer(minLength: 4)
            Button {
                moveOpeningElement(element, offset: -1)
            } label: {
                EditorSymbol("chevron.up", size: 14)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.editorInlineAction)
            .disabled(index == 0)
            .help("提前进入")
            Button {
                moveOpeningElement(element, offset: 1)
            } label: {
                EditorSymbol("chevron.down", size: 14)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.editorInlineAction)
            .disabled(index >= order.count - 1)
            .help("延后进入")
            EditorToggle(isOn: openingElementBinding(element))
        }
        .padding(.vertical, 2)
    }

    func openingElementIcon(_ element: OpeningSequenceElement) -> String {
        switch element {
        case .screen: "rectangle.on.rectangle"
        case .camera: "video.fill"
        case .stickers: "photo.on.rectangle.angled"
        }
    }

    func openingBinding<Value>(
        _ keyPath: WritableKeyPath<OpeningSequence, Value>,
        actionName: String
    ) -> Binding<Value> {
        editorOpeningBinding(
            store: editorStore,
            keyPath: keyPath,
            actionName: actionName,
            onError: onError
        )
    }

    func openingElementBinding(_ element: OpeningSequenceElement) -> Binding<Bool> {
        Binding(
            get: {
                editorStore.previewProject.openingSequence.includedElements.contains(element)
            },
            set: { included in
                updateOpeningSequence(
                    actionName: included ? "加入开场元素" : "移出开场元素"
                ) { sequence in
                    sequence.includedElements.removeAll { $0 == element }
                    if included { sequence.includedElements.append(element) }
                }
            }
        )
    }

    func moveOpeningElement(_ element: OpeningSequenceElement, offset: Int) {
        updateOpeningSequence(actionName: "调整开场顺序") { sequence in
            guard let source = sequence.elementOrder.firstIndex(of: element) else { return }
            let destination = min(max(source + offset, 0), sequence.elementOrder.count - 1)
            guard destination != source else { return }
            sequence.elementOrder.remove(at: source)
            sequence.elementOrder.insert(element, at: destination)
        }
    }

    func updateOpeningSequence(
        actionName: String,
        _ update: (inout OpeningSequence) -> Void
    ) {
        var project = editorStore.project
        update(&project.openingSequence)
        project.openingSequence.normalizeTiming()
        do {
            try editorStore.replaceProject(with: project, actionName: actionName)
        } catch {
            onError(error.localizedDescription)
        }
    }

    var inspectorUsesFrameStyle: Bool {
        let project = editorStore.previewProject
        guard let id = sceneEditingCandidateID, let segment = project.timeline.recordingSegment(id: id) else { return true }
        return EditorClipCanvasTools(segment: segment, project: project).hasFrame
    }

    private func resetMaterialPlacement() {
        var canvas = editorStore.sceneEditingProject.canvas
        canvas.contentScale = 1
        canvas.contentPosition = NormalizedPoint(x: 0.5, y: 0.5)
        performEditorCommand {
            try editorStore.replaceCanvas(with: canvas, actionName: "恢复位置与大小")
        }
    }

    private var mediaRotationTarget: EditorMediaRotationTarget? {
        if let id = sceneEditingCandidateID, let segment = editorStore.previewProject.timeline.recordingSegment(id: id) {
            return segment.media?.motionPath == nil ? .primary(id) : nil
        }
        guard case .fullRecording = editorStore.previewProject.timeline.sourceSequence,
              let segment = inspectorTimelineMap?.segments.first else { return nil }
        return .primary(segment.id, fullDuration: segment.sourceDuration)
    }

    private func layoutControls(framed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sliderRow("水平", value: canvasBinding(\.contentPosition.x, actionName: "移动屏幕素材"),
                      resetValue: 0.5, range: 0...1, interactionScope: .canvas, format: .percent,
                      showsCanvasValue: true)
            sliderRow("垂直", value: canvasBinding(\.contentPosition.y, actionName: "移动屏幕素材"),
                      resetValue: 0.5, range: 0...1, interactionScope: .canvas, format: .percent,
                      showsCanvasValue: true)
            sliderRow("素材缩放", value: canvasBinding(\.contentScale, actionName: "缩放屏幕素材"),
                      resetValue: CanvasStyle().contentScale,
                      range: 0.25...4, interactionScope: .canvas, format: .multiplier,
                      showsCanvasValue: true)
            if let target = mediaRotationTarget {
                EditorMediaRotationControls(editorStore: editorStore, target: target)
            }
            if framed {
                Rectangle().fill(EditorTheme.hairline).frame(height: 1)
                screenSurfaceSliders
            }
        }
        .padding(.bottom, 4)
    }

    /// Padding, corner, stroke and shadow are one family of "how the screen
    /// sits on the canvas": four knobs on one row.
    var screenAppearanceTarget: ScreenAppearanceTarget {
        if let id = sceneEditingCandidateID { return .segment(id) }
        if case let .primarySegment(id) = editorStore.selection,
           let context = primarySegmentContext(id: id) {
            return context.segment.media == nil ? .recording(context.segment.sourceID) : .insertedSegment(id)
        }
        if let map = inspectorTimelineMap,
           let segment = map.segment(atOutputTime: EditorPlaybackClockPolicy.frameLookupTime(playbackTime, duration: map.outputDuration)) {
            return segment.media == nil ? .recording(segment.sourceID) : .insertedSegment(segment.id)
        }
        return .recording(RecordingSource.primaryID)
    }

    var screenAppearanceCanvas: CanvasStyle {
        editorStore.previewProject.screenCanvas(for: screenAppearanceTarget)
    }

    private func screenAppearanceBinding<Value>(
        _ keyPath: WritableKeyPath<CanvasStyle, Value>,
        target: ScreenAppearanceTarget? = nil,
        actionName: String
    ) -> Binding<Value> {
        editorScreenAppearanceBinding(store: editorStore, target: target ?? screenAppearanceTarget,
            keyPath: keyPath, actionName: actionName, onError: onError)
    }

    private var screenSurfaceSliders: some View {
        let target = screenAppearanceTarget
        let canvas = editorStore.previewProject.screenCanvas(for: target)
        return EditorParameterGroup {
            sliderRow(
                "画布边距", label: "边距",
                value: canvasBinding(\.padding, actionName: "调整画布边距"),
                resetValue: CanvasStyle().padding,
                range: 0...360, interactionScope: .canvas, format: .points,
                showsCanvasValue: true
            )
            screenSurfaceDetails(target, canvas: canvas)
        }
    }

    @ViewBuilder
    private func screenSurfaceDetails(_ target: ScreenAppearanceTarget, canvas: CanvasStyle) -> some View {
        if canvas.screenFrame == .none {
            sliderRow(
                "画面圆角", label: "圆角",
                value: screenAppearanceBinding(\.cornerRadius, target: target, actionName: "调整画面圆角"),
                resetValue: CanvasStyle().cornerRadius,
                range: 0...160, interactionScope: .project, format: .points,
                showsCanvasValue: true
            )
        } else {
            sliderRow(
                "内容圆角", label: "圆角",
                value: screenFrameRadiusBinding(
                    \.screenFrameContentCornerRadius,
                    fallback: canvas.screenFrame.defaultContentCornerRadius,
                    target: target,
                    actionName: "调整样机内容圆角"
                ),
                resetValue: canvas.screenFrame.defaultContentCornerRadius,
                range: 0...160, interactionScope: .project, format: .points,
                showsCanvasValue: true
            )
        }
        sliderRow(
            "外描边", label: "描边",
            value: screenAppearanceBinding(\.borderWidth, target: target, actionName: "调整屏幕描边"),
            resetValue: CanvasStyle().borderWidth,
            range: 0...40, interactionScope: .project, format: .points,
            showsCanvasValue: true
        )
        if canvas.borderWidth > 0 {
            EditorTransactionalColorInput(
                editorStore: editorStore,
                title: "描边颜色",
                value: screenAppearanceBinding(
                    \.borderColor,
                    target: target,
                    actionName: "调整描边颜色"
                ),
                commandScope: .project,
                actionName: "调整描边颜色",
                onError: onError
            )
            sliderRow(
                "描边不透明度",
                value: screenAppearanceBinding(\.insetOpacity, target: target, actionName: "调整描边不透明度"),
                resetValue: CanvasStyle().insetOpacity,
                range: 0...1,
                interactionScope: .project,
                format: .percent
            )
        }
        sliderRow(
            "阴影强度", label: "阴影",
            value: screenAppearanceBinding(\.shadowStrength, target: target, actionName: "调整屏幕阴影"),
            resetValue: CanvasStyle().shadowStrength,
            range: 0...1, interactionScope: .project, format: .percent,
            showsCanvasValue: true
        )
    }

    var screenMockupSection: some View {
        let target = screenAppearanceTarget
        let canvas = editorStore.previewProject.screenCanvas(for: target)
        return VStack(alignment: .leading, spacing: 14) {

            EditorInspectorSection("样机", icon: .display, showsTitle: false) {
                EditorScreenFramePicker(editorStore: editorStore,
                                        target: target,
                                        screenImage: playbackController.pausedScreenImage,
                                        onError: onError)
                    .id(target)

                if canvas.screenFrame != .none {
                    EditorParameterGroup {
                        sliderRow(
                            "框体比例",
                            value: screenAppearanceBinding(\.screenFrameScale, target: target, actionName: "调整屏幕样机大小"),
                            resetValue: CanvasStyle().screenFrameScale,
                            range: 0.6...1.6, interactionScope: .project, format: .multiplier,
                            showsCanvasValue: true
                        )
                        if canvas.screenFrame.isWindowFrame
                            || canvas.screenFrame.isBrowserFrame {
                            sliderRow(
                                "顶栏高度",
                                value: screenAppearanceBinding(\.screenFrameToolbarScale, target: target, actionName: "调整样机顶栏高度"),
                                resetValue: CanvasStyle().screenFrameToolbarScale,
                                range: 0.65...1.6, interactionScope: .project, format: .multiplier,
                                showsCanvasValue: true
                            )
                        }
                        sliderRow(
                            "框体外圆角", label: "外圆角",
                            value: screenFrameRadiusBinding(
                                \.screenFrameOuterCornerRadius,
                                fallback: canvas.screenFrame
                                    .defaultOuterCornerRadius,
                                target: target,
                                actionName: "调整样机外圆角"
                            ),
                            resetValue: canvas.screenFrame.defaultOuterCornerRadius,
                            range: 0...160, interactionScope: .project, format: .points,
                            showsCanvasValue: true
                        )
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private func screenFrameRadiusBinding(
        _ keyPath: WritableKeyPath<CanvasStyle, Double?>,
        fallback: Double,
        target: ScreenAppearanceTarget? = nil,
        actionName: String
    ) -> Binding<Double> {
        let optionalBinding = screenAppearanceBinding(keyPath, target: target, actionName: actionName)
        return Binding(
            get: { optionalBinding.wrappedValue ?? fallback },
            set: { optionalBinding.wrappedValue = $0 }
        )
    }

    var cropInspector: some View {
        EditorCropInspector(cropDraft: $cropDraft, store: editorStore)
    }

    // MARK: - Primary segment panel

    struct PrimarySegmentPanelContext {
        let segment: ResolvedRecordingSegment
        let index: Int
        let total: Int
        let junctionBefore: EditorTimelineSegmentJunction?
        let junctionAfter: EditorTimelineSegmentJunction?
        let leadingGap: EditorTimelineLeadingGap?
        let trailingGap: EditorTimelineTrailingGap?
        let sourceDurations: [UUID: TimeInterval]
        let frameDuration: TimeInterval
    }

    func insertedMotionPath(_ id: UUID) -> String? {
        guard case let .edited(segments) = editorStore.project.timeline.sourceSequence else { return nil }
        return segments.first { $0.id == id }?.media?.motionPath
    }

    func insertedUsesFrameStyle(_ id: UUID) -> Bool {
        guard case let .edited(segments) = editorStore.project.timeline.sourceSequence else { return false }
        return segments.first { $0.id == id }?.media?.usesFrameStyle ?? false
    }

    /// Scope text only needs an interval. Avoid computing every cut and gap
    /// in the project just to label the two endpoints.
    func sceneScopeSegment(_ id: UUID) -> ResolvedRecordingSegment? {
        guard let map = inspectorTimelineMap,
              let index = timelineIndex.primaryIndex(for: map.segments).positions[id] else { return nil }
        return map.segments[index]
    }

    func spreadCounts(for id: UUID) -> (recording: Int, programme: Int) {
        guard let map = inspectorTimelineMap else { return (0, 0) }
        let index = timelineIndex.primaryIndex(for: map.segments)
        guard let i = index.positions[id], map.segments[i].media == nil else { return (0, 0) }
        return (index.recordingCounts[map.segments[i].sourceID, default: 0], index.ordinals.count)
    }

    func primarySegmentContext(id: UUID) -> PrimarySegmentPanelContext? {
        guard let map = inspectorTimelineMap,
              let index = timelineIndex.primaryIndex(for: map.segments).positions[id] else { return nil }
        let frameRate = max(editorStore.project.captureFrameRate(for: map.segments[index].sourceID).rawValue, 1)
        let audio = editorStore.project.timeline.primarySegmentAudioOverrides
        return PrimarySegmentPanelContext(
            segment: map.segments[index],
            index: index,
            total: map.segments.count,
            junctionBefore: EditorPrimaryTimelinePresentation.junction(before: index, in: map, audio: audio),
            junctionAfter: EditorPrimaryTimelinePresentation.junction(before: index + 1, in: map, audio: audio),
            leadingGap: EditorPrimaryTimelinePresentation.leadingGap(from: map),
            trailingGap: EditorPrimaryTimelinePresentation.trailingGap(from: map),
            sourceDurations: map.sourceDurations,
            frameDuration: 1 / Double(frameRate)
        )
    }

    /// Source, sound and edits live on the clip pane. Frame settings share
    /// the same canvas as the overview and retain this clip as their target.
    @ViewBuilder
    func primarySegmentInspector(id: UUID) -> some View {
        // The source, crop, embedded sound and edit sections can extend
        // several screens below the fold. Materialize them as they approach.
        LazyVStack(alignment: .leading, spacing: 14) {
            if let context = primarySegmentContext(id: id) {
                let isTitle = context.segment.media?.isDesignedTitle == true
                if isTitle, let media = context.segment.media, showsPrimarySegmentDetails {
                    EditorTitleSceneInspector(store: editorStore, target: .mainTrack(id),
                                              scene: media.titleScene, properties: media.properties)
                        .id(id)
                }
                primarySegmentSection(context)
                if showsPrimarySegmentDetails {
                    let project = editorStore.previewProject
                    appearanceRows(project.timeline.recordingSegment(id: id).map {
                        EditorClipCanvasTools(segment: $0, project: project)
                    })
                    if context.segment.media == nil {
                        recordingSourceSoundSection(context.segment)
                        primarySegmentCropSection(context)
                    } else if !isTitle && insertedSegmentHasControllableSound(context.segment) {
                        EditorInspectorSection("声音", icon: .speaker) {
                            VStack(alignment: .leading, spacing: 4) {
                                insertedSegmentSoundRows(segmentID: id, segment: context.segment)
                            }
                        }
                    }
                }

                if !isTitle, insertedMotionPath(id) != nil {
                    EditorMotionElementsSection(editorStore: editorStore, target: .mainTrack(id))
                    EditorInspectorSection("动效内容", icon: .sparkle) {
                        EditorInsertedMotionFields(editorStore: editorStore, segmentID: id)
                    }
                }

                primarySegmentEditingSection(id: id, context: context)
                primarySegmentDestructiveFooter(context: context)
            } else {
                EditorInspectorEmptyState(
                    title: "片段已不存在",
                    detail: "它可能已在时间线中删除或被撤销。",
                    systemImage: "film",
                    actionTitle: "返回画面设置",
                    action: { editorStore.selection = .canvas }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 声音 页在底部嵌了一份片段面板。片段页现在自己就有来源、外观和裁切，
    /// 整份嵌进去就是重复；在那一层只留时间与操作，面包屑的「片段」负责
    /// 回到完整的片段页。
    private var showsPrimarySegmentDetails: Bool {
        !(stackLevel == .settings && settingsPage == .sound)
    }

    func insertedSegmentHasControllableSound(_ segment: ResolvedRecordingSegment) -> Bool {
        guard let media = segment.media else { return false }
        if media.hasEmbeddedAudio { return true }
        return !editorStore.previewProject.timeline
            .associatedEffectAudioClips(overlappingStart: segment.outputStart, end: segment.outputEnd)
            .isEmpty
    }

    @ViewBuilder
    func insertedSegmentSoundRows(segmentID: UUID, segment: ResolvedRecordingSegment) -> some View {
        let detached = editorStore.previewProject.timeline.primarySegmentAudioOverrides[segmentID]?.videoAudio?.detachedGroup != nil
        let hasEmbedded = segment.media?.hasEmbeddedAudio == true && !detached
        if detached { Text(appLocalized("声音已分离到音频轨")).foregroundStyle(EditorTheme.secondaryText) }
        let defaultEmbeddedVolume = segment.media?.transferSound?.volume ?? 1
        let associatedClips = editorStore.previewProject.timeline.associatedEffectAudioClips(
            overlappingStart: segment.outputStart,
            end: segment.outputEnd
        )
        if hasEmbedded {
            let embeddedTitle = segment.media?.motionPath != nil ? "音效音量" : "音量"
            let embeddedDetail = (segment.media?.transferSound?.path ?? segment.media?.soundPath)
                .map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            audioVolumeRow(
                embeddedTitle,
                icon: .speaker,
                detail: embeddedDetail,
                value: editorPrimarySegmentAudioBinding(
                    store: editorStore,
                    segmentID: segmentID,
                    get: { _, overrides in overrides.systemVolume ?? defaultEmbeddedVolume },
                    set: { $0.systemVolume = min(max($1, 0), 1) },
                    actionName: "调整片段音量",
                    onError: onError
                ),
                resetValue: defaultEmbeddedVolume,
                isMuted: editorPrimarySegmentAudioBinding(
                    store: editorStore,
                    segmentID: segmentID,
                    get: { _, overrides in overrides.isSystemMuted ?? false },
                    set: { $0.isSystemMuted = $1 },
                    actionName: "切换片段静音",
                    onError: onError
                ),
                commandScope: .selection,
                accessibilityStem: "editor.inserted.audio"
            )
        }
        ForEach(associatedClips) { clip in
            let clipStem = URL(fileURLWithPath: clip.sourcePath).deletingPathExtension().lastPathComponent
            let rowTitle = (!hasEmbedded && associatedClips.count == 1) ? "音效音量" : clipStem
            audioVolumeRow(
                rowTitle,
                icon: .speaker,
                detail: URL(fileURLWithPath: clip.sourcePath).lastPathComponent,
                value: editorAudioClipBinding(
                    store: editorStore,
                    clipID: clip.id,
                    default: clip.volume,
                    keyPath: \.volume,
                    actionName: "调整音效音量",
                    onError: onError
                ),
                resetValue: EditorAudioClipDefaults(clip).volume,
                isMuted: editorAudioClipBinding(
                    store: editorStore,
                    clipID: clip.id,
                    default: clip.isMuted,
                    keyPath: \.isMuted,
                    actionName: "切换音效静音",
                    onError: onError
                ),
                commandScope: .selection,
                accessibilityStem: "editor.inserted.audioClip.\(clip.id.uuidString)"
            )
        }
    }

    /// 「裁切这份录制」在逐片段裁切已经存在的前提下会误导：裁切会话打开时
    /// 才选范围，这里只说明范围怎么选。
    @ViewBuilder
    private func primarySegmentCropSection(_ context: PrimarySegmentPanelContext) -> some View {
        let occurrences = editorStore.project.segmentCount(forSourceID: context.segment.sourceID)
        EditorInspectorSection("裁切", icon: .crop) {
            Button { editorStore.cropRecording(context.segment.sourceID) } label: {
                EditorSymbolLabel("裁切画面…", systemImage: "crop")
            }
            .buttonStyle(.editorQuiet)
            Text(appLocalized(occurrences > 1
                ? "这份录制在主轨上出现多次，裁切时可以选择只裁这一段，或整份录制。"
                : "这份录制只出现这一次，裁切作用于它本身。"))
                .font(.appUI(size: 11)).foregroundStyle(EditorTheme.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 「片段」区：这是第几段、来自哪份录制、在整片的哪个位置，倍速写在右上。
    /// 区间、时长、录到了什么这些读数谁都不是每次都要看，收进折叠的「详情」。
    @ViewBuilder
    private func primarySegmentSection(_ context: PrimarySegmentPanelContext) -> some View {
        EditorInspectorSection("片段信息", icon: .film, detail: playbackRateText(context.segment.playbackRate)) {
            if showsPrimarySegmentDetails {
                HStack(spacing: 8) {
                    Text("\(segmentTimestamp(context.segment.outputStart)) – \(segmentTimestamp(context.segment.outputEnd))")
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    Text(String(format: appLocalized("共 %lld 段"), Int64(context.total)))
                }
                .font(EditorTypography.controlLabel)
                .foregroundStyle(EditorTheme.secondaryText)
                .lineLimit(1)
                segmentCropScope(context.segment.id)
            }
            if context.segment.media == nil, showsPrimarySegmentDetails {
                recordingSourceCard(context.segment)
            }

            if context.total > 1, let map = inspectorTimelineMap {
                EditorSegmentMap(
                    segments: map.segments,
                    selectedIndex: context.index,
                    totalDuration: map.segments.last?.outputEnd ?? 0
                )
                .padding(.vertical, 2)
            }

            EditorDisclosure("详情") {
                VStack(spacing: 8) {
                    primarySegmentInfoRow(
                        "输出时长",
                        value: segmentTimestamp(context.segment.outputDuration),
                        systemImage: "clock"
                    )
                    primarySegmentInfoRow(
                        "输出区间",
                        value: "\(segmentTimestamp(context.segment.outputStart)) – "
                            + segmentTimestamp(context.segment.outputEnd),
                        systemImage: "rectangle.inset.filled"
                    )
                    primarySegmentInfoRow(
                        "源区间",
                        value: "\(segmentTimestamp(context.segment.sourceStart)) – "
                            + segmentTimestamp(context.segment.sourceEnd),
                        systemImage: "film.stack"
                    )
                    if context.segment.media == nil {
                        recordingAvailabilityRow("麦克风", recorded: microphoneHasAudio)
                        recordingAvailabilityRow(
                            "摄像头",
                            recorded: editorStore.project.source(context.segment.sourceID)?.media.camera != nil
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 分割、合并、还原剪切在时间线上都有手势、快捷键和右键菜单，面板里
    /// 再铺一遍长列表只是噪音；它们收进「更多剪辑操作」，还原剪切的
    /// "已剪多少"仍能看到。删除不在这里：破坏性操作在页面最底下。
    @ViewBuilder
    private func primarySegmentEditingSection(id: UUID, context: PrimarySegmentPanelContext) -> some View {
        EditorInspectorSection("剪辑", icon: .scissors) {
            EditorDisclosure("更多剪辑操作") {
                VStack(spacing: 2) {
                    segmentActionRow(
                        "在播放头处分割",
                        icon: "scissors",
                        disabled: !canSplitPrimarySegmentFromInspector(context: context),
                        help: canSplitPrimarySegmentFromInspector(context: context)
                            ? String(format: appLocalized("在播放头处分割（%@）"), editorStore.shortcuts[.split].label)
                            : "把播放头移进这个片段内部后才能分割"
                    ) {
                        splitPrimarySegmentFromInspector(context: context)
                    }

                    if let junctionBefore = context.junctionBefore,
                       junctionBefore.hasRemovedSourceGap {
                        segmentActionRow(
                            String(format: appLocalized("还原之前的剪切（已剪 %@）"),
                                   segmentTimestamp(junctionBefore.removedDuration)),
                            icon: "arrow.uturn.backward"
                        ) {
                            restorePrimaryGapFromInspector(
                                junction: junctionBefore,
                                sourceDurations: context.sourceDurations
                            )
                        }
                    }

                    if let junctionAfter = context.junctionAfter {
                        if junctionAfter.hasRemovedSourceGap {
                            segmentActionRow(
                                String(format: appLocalized("还原之后的剪切（已剪 %@）"),
                                       segmentTimestamp(junctionAfter.removedDuration)),
                                icon: "arrow.uturn.backward"
                            ) {
                                restorePrimaryGapFromInspector(
                                    junction: junctionAfter,
                                    sourceDurations: context.sourceDurations
                                )
                            }
                        } else {
                            segmentActionRow(
                                "合并与下一片段",
                                icon: "link"
                            ) {
                                mergeWithNextSegmentFromInspector(context: context)
                            }
                        }
                    }

                    if let leadingGap = context.leadingGap,
                       leadingGap.nextSegmentID == id {
                        segmentActionRow(
                            "还原开头剪切（已剪 \(segmentTimestamp(leadingGap.removedDuration))）",
                            icon: "arrow.uturn.backward"
                        ) {
                            do {
                                try editorStore.restorePrimaryLeadingGap(
                                    sourceDurations: context.sourceDurations,
                                    actionName: "还原开头剪切"
                                )
                            } catch {
                                onError(error.localizedDescription)
                            }
                        }
                    }

                    if let trailingGap = context.trailingGap,
                       trailingGap.previousSegmentID == id {
                        segmentActionRow(
                            "还原结尾剪切（已剪 \(segmentTimestamp(trailingGap.removedDuration))）",
                            icon: "arrow.uturn.backward"
                        ) {
                            do {
                                try editorStore.restorePrimaryTrailingGap(
                                    sourceDurations: context.sourceDurations,
                                    actionName: "还原结尾剪切"
                                )
                            } catch {
                                onError(error.localizedDescription)
                            }
                        }
                    }
                }
                .padding(4)
                .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 删除是这一页唯一不可挽回的操作，所以它不混在别的分区里：它在页面最
    /// 底下，和上面的内容之间只有「剪辑」那一区收尾的分隔线——页面上每一区
    /// 之间都是这条线，删除也就读作"这一段结束之后的事"。
    @ViewBuilder
    private func primarySegmentDestructiveFooter(context: PrimarySegmentPanelContext) -> some View {
        segmentActionRow(
            "删除这个片段",
            icon: "trash",
            destructive: true
        ) {
            deletePrimarySegmentFromInspector(context: context)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }


    func primarySegmentInfoRow(
        _ title: String,
        value: String,
        systemImage: String
    ) -> some View {
        HStack(spacing: 8) {
            EditorSymbol(systemImage, size: 13)
                .font(.appUI(size: 10, weight: .semibold))
                .foregroundStyle(EditorTheme.chrome(0.52))
                .frame(width: 14)
            Text(appLocalized(title))
                .foregroundStyle(EditorTheme.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .font(.appUI(size: 11))
        .frame(maxWidth: .infinity)
    }

    func playbackRateText(_ rate: Double) -> String {
        if abs(rate.rounded() - rate) < 0.000_1 {
            return "\(Int(rate.rounded()))×"
        }
        return EditorSliderValueFormat.compact(rate, unit: "×")
    }

    /// One row inside the grouped 片段操作 list: icon tile + title + hover lift.
    @ViewBuilder
    func segmentActionRow(
        _ title: String,
        icon: String,
        destructive: Bool = false,
        disabled: Bool = false,
        help: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let row = Button(action: action) {
            HStack(spacing: 9) {
                EditorSymbol(icon, size: 13.5)
                    .font(.appUI(size: 11, weight: .semibold))
                    .foregroundStyle(
                        destructive
                            ? EditorTheme.focus
                            : EditorTheme.primaryText.opacity(0.68)
                    )
                    .frame(width: 24, height: 24)
                    .background(
                        destructive
                            ? EditorTheme.selectionWash
                            : EditorTheme.chrome(0.055),
                        in: Circle()
                    )
                Text(appLocalized(title))
                    .font(.appUI(size: 13, weight: .medium))
                    .foregroundStyle(
                        destructive ? EditorTheme.focus : EditorTheme.primaryText
                    )
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(SegmentActionRowStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)

        if let help {
            row.help(appLocalized(help))
        } else {
            row
        }
    }

    func canSplitPrimarySegmentFromInspector(context: PrimarySegmentPanelContext) -> Bool {
        playbackTime - context.segment.outputStart >= context.frameDuration
            && context.segment.outputEnd - playbackTime >= context.frameDuration
    }

    func splitPrimarySegmentFromInspector(context: PrimarySegmentPanelContext) {
        let rightID = UUID()
        do {
            try editorStore.splitPrimarySegment(
                atOutputTime: playbackTime,
                sourceDurations: context.sourceDurations,
                newRightSegmentID: rightID,
                actionName: "分割主片段"
            )
        } catch {
            onError(error.localizedDescription)
            return
        }
        // 与时间线 S 键同一习惯：分割后选中右侧新片段。
        editorStore.selection = .primarySegment(rightID)
    }

    func deletePrimarySegmentFromInspector(context: PrimarySegmentPanelContext) {
        do {
            try editorStore.removePrimarySegment(
                id: context.segment.id,
                sourceDurations: context.sourceDurations,
                actionName: "删除主片段"
            )
        } catch {
            onError(error.localizedDescription)
            return
        }
        editorStore.selection = .canvas
    }

    func restorePrimaryGapFromInspector(
        junction: EditorTimelineSegmentJunction,
        sourceDurations: [UUID: TimeInterval]
    ) {
        do {
            try editorStore.restorePrimaryGap(
                previousSegmentID: junction.previousSegmentID,
                nextSegmentID: junction.nextSegmentID,
                sourceDurations: sourceDurations,
                actionName: "还原该处剪切"
            )
        } catch {
            onError(error.localizedDescription)
        }
    }

    func mergeWithNextSegmentFromInspector(context: PrimarySegmentPanelContext) {
        guard let junctionAfter = context.junctionAfter else { return }
        do {
            try editorStore.mergeAdjacentPrimarySegments(
                previousSegmentID: junctionAfter.previousSegmentID,
                nextSegmentID: junctionAfter.nextSegmentID,
                sourceDurations: context.sourceDurations,
                actionName: "合并相邻主片段"
            )
        } catch {
            onError(error.localizedDescription)
        }
    }

    func segmentTimestamp(_ time: TimeInterval) -> String {
        let centiseconds = max(Int((time * 100).rounded(.down)), 0)
        let minutes = centiseconds / 6_000
        let seconds = (centiseconds / 100) % 60
        let fraction = centiseconds % 100
        return String(format: "%d:%02d.%02d", minutes, seconds, fraction)
    }

    private func lensControls(followsPointer: Bool, manualZoom: Bool = false) -> some View {
        let selection = editorStore.selection
        let shot = editorStore.previewProject.shotLens(for: selection)
        let lens = shot ?? editorStore.sceneEditingPreviewProject.motion.lens
        let scope = shot == nil ? sceneScopeLabel ?? appLocalized("全片")
            : appLocalized(motionInspectorMode == .screen3D ? "当前屏幕 3D" : "当前缩放")
        let command: EditorInteractionCommandScope = shot == nil ? .motion : .selection
        func lensBinding<Value>(_ key: WritableKeyPath<RecordingLens, Value>, actionName: String) -> Binding<Value> {
            if let selection, shot != nil {
                return editorShotLensBinding(store: editorStore, selection: selection,
                    actionName: actionName, onError: onError)[dynamicMember: key]
            }
            return motionBinding(\.lens, actionName: actionName)[dynamicMember: key]
        }
        return Group {
            if !manualZoom, shot == nil || shotPage == .framing {
                EditorInspectorSection("运镜风格", icon: .zoom, detail: scope) {
                    EditorSegmentedControl(
                        options: RecordingLensMode.allCases,
                        title: { $0.rawValue },
                        selection: lensBinding(\.mode, actionName: "切换自动运镜")
                    )
                    if followsPointer && lens.mode != .classic {
                        sliderRow("跟随阈值", value: lensBinding(\.threshold, actionName: "调整跟随阈值"),
                                  resetValue: RecordingLens().threshold,
                                  range: 0.08...0.38, interactionScope: command, format: .percent)
                            .help(appLocalized("数值越大，鼠标在画面内移动时越不容易带动镜头。"))
                    }
                }
            }
            if shot == nil || shotPage == .timing {
                EditorParameterGroup {
                    EditorToggle(isOn: lensBinding(\.motionBlurEnabled, actionName: "切换运动模糊"), title: "运动模糊")
                        .accessibilityIdentifier("editor.motion.motionBlur")
                        .help(appLocalized("镜头移动时柔化运动轨迹，停稳后恢复清晰。"))
                    if lens.motionBlurEnabled {
                        sliderRow("模糊强度", value: lensBinding(\.motionBlurStrength, actionName: "调整运动模糊"),
                                  resetValue: RecordingLens().motionBlurStrength,
                                  range: 0...1, interactionScope: command, format: .percent)
                    }
                }
            }
            if let selection, shot != nil {
                if shotPage == .effects {
                    screenEffectControls(.shot(selection))
                } else if !editorStore.previewProject.timeline.localComponents(for: selection)
                    .intersection(shotPage == .timing ? .motionBlur : .tracking).isEmpty {
                    resetShotButton(selection, fields: shotPage == .timing ? .motionBlur : .tracking)
                }
            } else {
                detailRow(.screenEffects, value: screenEffectSummary)
            }
        }
    }

    var motionInspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            if motionInspectorMode == .zoom, let index = selectedZoomAnimationIndex {
                let zoom = editorStore.previewProject.zoomAnimations[index]
                if zoom.target == .recording {
                    if shotPage == .framing {
                        EditorSegmentedControl(
                            options: [ZoomKeyframeOrigin.automatic, .manual],
                            title: { $0 == .automatic ? "自动跟随" : "手动定位" },
                            selection: zoomAnimationOriginBinding(index)
                        )
                    } else {
                        lensControls(followsPointer: zoom.origin == .automatic, manualZoom: zoom.origin == .manual)
                    }
                }
                if shotPage != .effects || zoom.target != .recording { zoomInspector }
            } else if motionInspectorMode == .zoom {
                motionTypeSelector
                zoomInspector
                lensControls(followsPointer: true)
            } else if case let .screenMotion(id) = editorStore.selection {
                let clip = editorStore.previewProject.timeline.screenMotionClips.first { $0.id == id }
                if shotPage == .framing, let clip {
                    let tracking = screenMotionOriginBinding(id)
                    EditorToggle(isOn: Binding(
                        get: { tracking.wrappedValue == .automatic },
                        set: { tracking.wrappedValue = $0 ? .automatic : .manual }
                    ), title: "跟随鼠标")
                    .disabled(!projectHasPointerEvents && clip.origin != .automatic)
                    .accessibilityIdentifier("editor.motion.pointerFollow")
                    .help(appLocalized(projectHasPointerEvents
                        ? "拖动锚点调整构图，鼠标移出跟随范围后再平移。"
                        : "当前录制没有鼠标轨迹 · 保持固定锚点"))
                }
                if let clip {
                    lensControls(followsPointer: clip.origin == .automatic)
                }
                if shotPage != .effects || clip == nil {
                    ScreenMotionTargetInspector(
                        editorStore: editorStore, mediaSession: mediaSession, playbackController: playbackController,
                        sourcePixelSize: sourcePixelSize, hasPointerEvents: projectHasPointerEvents,
                        clipID: id, showsTiming: shotPage == .timing, onError: onError
                    )
                }
            } else {
                motionTypeSelector
                let source = editorStore.sceneEditingPreviewProject
                EditorScreenMotionStage(
                    screenImage: playbackController.pausedScreenImage,
                    canvas: source.canvas, motion: source.motion,
                    style: source.motion.defaultScreenMotion ?? AppPreferences.rememberedScreenMotionCreationStyle
                )

                MotionInspectorScopeHeader(
                    title: "屏幕 3D",
                    statusTitle: "未选中片段",
                    showsContextHeader: false,
                    addTitle: "在播放头添加屏幕 3D",
                    onAdd: addScreenMotionAtPlayhead
                )

                if !editorStore.project.timeline.screenMotionClips.isEmpty,
                   !visibleTimelineTracks.contains(.screenMotion) {
                    Button {
                        visibleTimelineTracks.insert(.screenMotion)
                    } label: {
                        EditorSymbolLabel("显示屏幕 3D 轨道", systemImage: "eye")
                    }
                    .buttonStyle(.editorQuiet)
                }

                motionCreationDefaults
                lensControls(followsPointer: false)
            }
        }
    }

    private var motionTypeSelector: some View {
        EditorSegmentedControl(
            options: EditorMotionInspectorMode.allCases,
            title: { $0 == .screen3D ? "屏幕 3D" : "缩放" },
            icon: { $0 == .screen3D ? "cube.transparent" : "scope" },
            selection: Binding(
                get: { motionInspectorMode },
                set: { mode in
                    guard mode != motionInspectorMode else { return }
                    editorStore.selection = mode == .screen3D ? .screenMotionTrack : .zoomTrack
                }
            )
        )
    }

    var zoomInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let index = selectedZoomAnimationIndex {
                let animation = editorStore.previewProject.zoomAnimations[index]
                let zoomTrack = ZoomAnimationTrack(
                    editorStore.previewProject.zoomAnimations, outputDuration: timelineDuration
                ).forTarget(animation.target)
                if shotPage != .timing {
                    sliderRow(
                        animation.paceMode == .slowPush ? "终点比例" : "放大比例",
                        label: animation.paceMode == .slowPush ? "终点" : "放大",
                        value: zoomAnimationDoubleBinding(index, keyPath: \.scale),
                        resetValue: editorStore.project.motion.defaultZoomScale ?? AppPreferences.rememberedZoomCreationScale,
                        range: 1...6, format: .multiplier, showsCanvasValue: true
                    )
                    let timeline = editorStore.previewProject.timeline
                    let video = animation.target == .overlayVideo ? timeline.focusMapVideo(for: animation, at: playbackTime) : nil
                    if !timeline.videoClips.isEmpty || animation.target == .overlayVideo {
                        EditorInspectorSection("缩放对象", icon: .zoom) {
                            EditorSegmentedControl(options: ZoomTarget.allCases, title: { $0 == .recording ? "主画面" : "叠加视频" },
                                selection: Binding(get: { animation.target }, set: { target in
                                    guard target != animation.target else { return }
                                    var changed = animation
                                    changed.target = target
                                    if target == .overlayVideo { changed.origin = .manual }
                                    updateZoomAnimation(changed)
                                }))
                        }
                    }
                    if animation.target == .overlayVideo && video == nil {
                        Text("此处没有可缩放的叠加视频").font(.caption).foregroundStyle(EditorTheme.secondaryText)
                    } else {
                        ZoomFocusMap(
                            mediaSession: mediaSession,
                            outputTime: video.map { clip in
                                if clip.timing.contains(playbackTime), playbackTime >= animation.startTime,
                                   playbackTime < animation.effectEndTime { return playbackTime }
                                return max(animation.startTime, clip.timing.startTime)
                            } ?? animation.startTime,
                            sourcePixelSize: video.map { CGSize(width: 1, height: $0.aspect) } ?? sourcePixelSize,
                            overlay: video,
                            focus: displayedZoomFocusBinding(index),
                            refreshesDuringPlayback: animation.origin == .automatic,
                            isPlaying: playbackController.isPlaying,
                            onEditingChanged: {
                                updateEditorContinuousInteraction(
                                    store: editorStore, isEditing: $0,
                                    commandScope: .selection,
                                    actionName: "调整缩放焦点",
                                    onError: onError
                                )
                            },
                            onEditingCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: {
                                updateEditorTextPreviewValidity(
                                    store: editorStore, isValid: $0,
                                    commandScope: .selection, selection: .zoom(animation.id),
                                    actionName: "调整缩放焦点"
                                )
                            }
                        )
                    }
                    if animation.target == .recording && shotPage == .framing {
                        // Keep the shared map above the optional controls. A first drag
                        // previews manual focus immediately, but even a scrolled inspector
                        // must keep its full content height until the gesture commits.
                        let origin = editorStore.project.zoomAnimations.first { $0.id == animation.id }?.origin
                            ?? animation.origin
                        if origin == .automatic {
                            EditorInfoNote(
                                systemImage: "cursorarrow.motionlines",
                                lines: [appLocalized("录制鼠标位置 · 调整焦点切换为手动定位")]
                            )
                        }
                        lensControls(followsPointer: origin == .automatic, manualZoom: origin == .manual)
                    }
                } else {
                    EditorInspectorSection("缩放曲线", icon: .speed) {
                        EditorSegmentedControl(
                            options: [ZoomPaceMode.slowPush, .pullBack, .hold],
                            title: { $0.libraryTitle },
                            selection: Binding(
                                get: { animation.paceMode },
                                set: { mode in
                                    guard mode != animation.paceMode else { return }
                                    updateZoomAnimation(editorStore.changingPace(of: animation, to: mode))
                                }
                            )
                        )
                        EditorZoomEnvelope(
                            editorStore: editorStore,
                            animation: zoomTrack.animations.first(where: { $0.id == animation.id }) ?? animation,
                            track: zoomTrack,
                            scale: zoomAnimationDoubleBinding(index, keyPath: \.scale),
                            enter: zoomAnimationTransitionDurationBinding(index, entering: true),
                            exit: zoomAnimationTransitionDurationBinding(index, entering: false),
                            playbackTime: playbackTime,
                            onError: onError
                        )
                        EditorParameterGroup {
                            if animation.paceMode == .hold {
                                sliderRow(
                                    "进入时长", label: "进入",
                                    value: zoomAnimationTransitionDurationBinding(index, entering: true),
                                    resetValue: editorStore.project.motion.defaultZoomTransitionDuration,
                                    range: 0...3, format: .seconds,
                                    showsCanvasValue: true
                                )
                            }
                            if animation.paceMode != .pullBack {
                                sliderRow(
                                    "退出时长", label: "退出",
                                    value: zoomAnimationTransitionDurationBinding(index, entering: false),
                                    resetValue: editorStore.project.motion.defaultZoomTransitionDuration,
                                    range: 0...3, format: .seconds,
                                    showsCanvasValue: true
                                )
                            }
                        }
                        .padding(.top, 4)
                        if animation.paceMode == .slowPush {
                            let startScale = zoomTrack.adjacentPreviousClip(to: animation)?.scale ?? 1
                            Text(String(
                                format: appLocalized("整段从 %@ 缓缓推进至 %@（退出设 0s 可保持到结尾）"),
                                EditorSliderValueFormat.multiplier.text(for: startScale),
                                EditorSliderValueFormat.multiplier.text(for: animation.scale)
                            ))
                            .font(.appUI(size: 11))
                            .foregroundStyle(EditorTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        if animation.paceMode == .pullBack {
                            Text(appLocalized("先聚焦，再沿整段拉回原景。拖动曲线上的圆点调整起始倍率。"))
                                .font(.appUI(size: 11))
                                .foregroundStyle(EditorTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            zoomTransitionAvailability(animation)
                        }
                        Button {
                            applySelectedZoomScaleToAll(animation.scale)
                        } label: {
                            EditorSymbolLabel("将倍率应用到全部缩放", systemImage: "square.stack.3d.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.editorQuiet)
                        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                        .disabled(editorStore.previewProject.zoomAnimations.count < 2)
                        .help("应用倍率到全部缩放")
                    }

                    EditorInspectorSection("片段时间", icon: .clock, showsTitle: false) {
                        EditorDisclosure(
                            "片段时间",
                            detail: String(
                                format: appLocalized("开始 %@ · 范围 %@"),
                                EditorSliderValueFormat.seconds.text(for: animation.startTime),
                                EditorSliderValueFormat.seconds.text(for: animation.duration)
                            )
                        ) {
                            VStack(spacing: 9) {
                                zoomTimeStepper(
                                    "开始位置",
                                    value: zoomAnimationStartBinding(index),
                                    range: 0...max(timelineDuration - 0.16, 0),
                                    resolvedValue: { resolvedZoomStartValue(index, proposed: $0) }
                                )
                                zoomTimeStepper(
                                    "片段长度",
                                    value: zoomAnimationDurationBinding(index),
                                    range: 0.16...max(timelineDuration, 0.16),
                                    resolvedValue: { resolvedZoomDurationValue(index, proposed: $0) }
                                )
                            }
                        }
                    }
                }

                Button("删除片段", role: .destructive) {
                    if let selectedZoomID {
                        do {
                            try editorStore.removeZoom(id: selectedZoomID, actionName: "删除缩放")
                        } catch {
                            onError(error.localizedDescription)
                        }
                    }
                    selectedZoomID = nil
                }
                .buttonStyle(.editorDestructive)
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                .padding(.top, 4)
            } else if case .zoom = editorStore.selection {
                EditorInspectorEmptyState(
                    title: "缩放片段已不存在",
                    detail: "它可能已在时间线中删除或被撤销。",
                    systemImage: "scope",
                    actionTitle: "返回缩放",
                    action: { editorStore.selection = .zoomTrack }
                )
            } else {
                EditorMovementShelf(store: editorStore, session: mediaSession, clock: restingClock) { pace in
                    visibleTimelineTracks.insert(.zoom)
                    onMovement(pace)
                }
                if !visibleTimelineTracks.contains(.zoom) {
                    HStack(spacing: 10) {
                        EditorSymbolLabel("运镜轨道已隐藏", systemImage: "eye.slash")
                            .font(EditorTypography.controlLabel)
                            .foregroundStyle(EditorTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("显示") {
                            visibleTimelineTracks.insert(.zoom)
                        }
                        .buttonStyle(.editorQuiet)
                        .help("显示运镜轨道")
                        .fixedSize(horizontal: true, vertical: false)
                        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                        .accessibilityIdentifier("editor.inspector.zoom.show-track")
                        .onKeyPress(keys: [.return], phases: .down) { press in
                            guard !isCropping,
                                  press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                                return .ignored
                            }
                            visibleTimelineTracks.insert(.zoom)
                            return .handled
                        }
                    }
                    .padding(.horizontal, EditorInterfaceSpacing.tileInset)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.card, style: .continuous))
                }

                motionCreationDefaults
            }
        }
    }

    @ViewBuilder
    var motionCreationDefaults: some View {
        EditorInspectorSection("新建片段", icon: .plus, detail: sceneScopeLabel ?? appLocalized("全片")) {
            sliderRow(
                "过渡时长",
                value: motionBinding(
                    \.defaultZoomTransitionDuration,
                    actionName: "调整默认过渡时长"
                ),
                resetValue: MotionStyle().defaultZoomTransitionDuration,
                range: 0...3,
                interactionScope: .motion,
                format: .seconds
            )
        }

    }
}

/// Row body for the grouped 片段操作 list: clear normally, a soft rounded
/// lift on hover or press so the whole panel reads as one list.
private struct SegmentActionRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> Body {
        Body(configuration: configuration)
    }

    struct Body: View {
        let configuration: Configuration
        @State private var hovered = false

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: EditorInterfaceRadius.card - 4, style: .continuous)
                        .fill(
                            EditorTheme.chrome(
                                configuration.isPressed ? 0.10 : hovered ? 0.06 : 0
                            )
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: EditorInterfaceRadius.card - 4, style: .continuous))
                .appKeyboardFocus(
                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.card - 4, style: .continuous)
                )
                .onHover { hovered = $0 }
                .animation(SpringMotion.hover, value: hovered)
        }
    }
}

/// Scopes `SystemWallpaperCatalog` observation to the frame preview header so
/// wallpaper catalog updates never re-evaluate the entire inspector panel.
private struct EditorWallpaperAwareFramePreview: View {
    let canvas: CanvasStyle
    let wallpaperSource: BackgroundSource
    let screenImage: NSImage?
    let usesFrameStyle: Bool
    let isMainTrackImage: Bool
    let sourceAspectRatio: Double
    let canvasAspectRatio: Double
    @ObservedObject private var systemWallpaperCatalog = SystemWallpaperCatalog.shared

    private var wallpaperAsset: SystemWallpaperAsset? {
        switch wallpaperSource {
        case let .systemImage(absolutePath), let .systemVideo(absolutePath):
            return systemWallpaperCatalog.asset(forPath: absolutePath)
        default:
            return nil
        }
    }

    var body: some View {
        EditorFramePreview(
            canvas: canvas,
            screenImage: screenImage,
            usesFrameStyle: usesFrameStyle,
            isMainTrackImage: isMainTrackImage,
            wallpaper: wallpaperAsset,
            sourceAspectRatio: sourceAspectRatio,
            canvasAspectRatio: canvasAspectRatio
        )
    }
}
