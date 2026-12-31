import AppKit
import Combine
import Foundation
import Observation
import RecorderCore


/// Each clip reads one subscript. A marquee, hover or normal click invalidates
/// just the changed IDs without a publisher (or retained view) per segment.
@MainActor @Observable
final class EditorClipMembership {
    @ObservationIgnored private var members: Set<UUID> = []

    subscript(id: UUID) -> Bool {
        access(keyPath: \.[id])
        return members.contains(id)
    }

    func replace(with next: Set<UUID>) {
        for id in members.symmetricDifference(next) {
            withMutation(keyPath: \.[id]) {
                if next.contains(id) { members.insert(id) } else { members.remove(id) }
            }
        }
    }
}

/// Project selection onto each lane. Unchanged lanes do not observe the
/// workspace selection itself, even when another lane changes every click.
@MainActor @Observable
final class EditorTimelineFocus {
    // Updated by the filmstrip when the selected segment leaves the viewport.
    var offscreenPrimaryID: UUID?
    private(set) var primaryID: UUID?
    private(set) var zoom: EditorSelection?
    private(set) var screenMotion: EditorSelection?
    private(set) var cameraMotionID: UUID?
    private(set) var overlay: EditorSelection?

    func update(_ selection: EditorSelection?) {
        let primaryID = EditorTimelineSelectionPresentation.primarySegmentID(from: selection)
        let zoom: EditorSelection? = switch selection {
        case .zoom, .zoomTrack: selection
        default: nil
        }
        let screenMotion: EditorSelection? = switch selection {
        case .screenMotion, .screenMotionTrack: selection
        default: nil
        }
        let cameraID: UUID? = if case let .cameraMotion(id) = selection { id } else { nil }
        let overlay: EditorSelection? = switch selection {
        case .screenEffect, .mosaic, .sticker, .animation, .subtitle, .audioClip, .videoClip: selection
        default: nil
        }
        if self.primaryID != primaryID { self.primaryID = primaryID }
        if self.zoom != zoom { self.zoom = zoom }
        if self.screenMotion != screenMotion { self.screenMotion = screenMotion }
        if cameraMotionID != cameraID { cameraMotionID = cameraID }
        if self.overlay != overlay { self.overlay = overlay }
    }
}

// MARK: - Editor store

/// SwiftUI subscribes to properties at their read sites. A library reveal,
/// inspector scope change or camera control must not publish a new document.
@MainActor @Observable
final class EditorStore {
    let cropSession = EditorCropSession()
    var monitorMode = EditorMonitorViewMode()
    /// Monitor-only comparison. Never part of a document, export or undo command.
    var comparesScreenEffects = false
    /// EDT-054: places a bin asset at the playhead; installed by EditorView,
    /// which owns playback time, media duration and project file import.
    var mediaRevealID: UUID?
    let mediaSelection = EditorMediaSelection()
    /// Repeated clicks on an already selected hint must still reveal its controls.
    var keyboardInspectorRevealID = UUID()
    /// This is a temporary editing surface, never a visibility or playback preference.
    var showsKeyboardTrack = false {
        didSet {
            if !showsKeyboardTrack, case .keyboard = selection { selection = nil }
        }
    }

    var selectedKeyboardID: KeyboardHintClip.ID? {
        if case let .keyboard(id) = selection { return id }
        return nil
    }
    @ObservationIgnored private var mediaExcerpts: [String: EditorMediaExcerpt] = [:]

    func mediaExcerpt(for path: String) -> EditorMediaExcerpt {
        if let existing = mediaExcerpts[path] { return existing }
        let source = EditorMediaExcerpt(path: path)
        mediaExcerpts[path] = source
        return source
    }

    // Page changes belong to this window. Persist on departure so the
    // preferences of unrelated panels are not refreshed on every click.
    var libraryPage = EditorLibraryPanel.lastPage()
    @ObservationIgnored var titleLibrary: TitleTemplateLibrary = .shared
    @ObservationIgnored var titleWorkshopLoad: UUID?
    var titleWorkshop: TitleWorkshopRequest?
    var revealTitleTemplate: UUID?
    let stickerShelf: StickerShelfState
    /// Ephemeral feedback belongs to this editor, never the saved project.
    let agentTimelineActivity = AgentTimelineActivity()
    /// Explicit reveals (library, inspector, paste) open the relevant
    /// group. Ordinary playback and selection never undo a manual fold.
    let trackReveal = PassthroughSubject<EditorSelection, Never>()
    // Keep live marquee membership separate from the settled inspector group.
    // Empty clicks outside the timeline must clear both, even with no lead clip.
    var timelineGroupDraft: Set<EditorSelection> = []
    /// The ruler selects a particular use of a source marker. Like a camera
    /// sync anchor, it owns commands without adding an inspector page.
    var timelineMarkerSelection: EditorRecordingMarker.ID?
    var cameraSyncSelection: UUID? {
        didSet { if cameraSyncSelection != nil { timelineMarkerSelection = nil } }
    }
    let canvasParameter = CanvasParameterFeedback()
    /// Active direct mask-framing mode on the monitor camera bubble; mirrored
    /// by the right inspector to auto-expand the "蒙版内取景" disclosure.
    var isCameraMaskFramingActive = false
    /// Library keyboard commands must not delete/copy the last timeline selection.
    @ObservationIgnored var mediaLibraryHasKeyboardFocus = false

    /// A bin reveal yields before it focuses the imported asset. A placement
    /// or a timeline click supersedes that request, even on the same clip.
    func claimTimelineKeyboardFocus() {
        if mediaRevealID != nil { mediaRevealID = nil }
        if !mediaSelection.ids.isEmpty { mediaSelection.ids.removeAll() }
        mediaLibraryHasKeyboardFocus = false
    }

    var hasSelectedClips: Bool {
        selectedKeyboardID != nil || EditorTimelineDeleteTarget(selection: selection) != nil || !selectedPrimarySegmentIDs.isEmpty
            || !timelineGroupDraft.isEmpty || !groupSelection.isEmpty || cameraSyncSelection != nil
    }

    /// Only the background behind controls and clips owns this action.
    func clearWorkspaceSelection() {
        claimTimelineKeyboardFocus()
        EditorAssetMonitor.shared.returnToProgramme()
        MediaAudition.shared.stop()
        if !selectedPrimarySegmentIDs.isEmpty { selectedPrimarySegmentIDs.removeAll() }
        if !timelineGroupDraft.isEmpty { timelineGroupDraft.removeAll() }
        if !groupSelection.isEmpty { groupSelection.removeAll() }
        if cameraSyncSelection != nil { cameraSyncSelection = nil }
        if timelineMarkerSelection != nil { timelineMarkerSelection = nil }
        if selection != nil, !cropPresentation.isActive { selection = nil }
    }

    @ObservationIgnored var isRemovingProjectMedia = false
    @ObservationIgnored var recordingDurations: () -> [UUID: TimeInterval] = { [:] }
    /// Inserts a recording into the main track: at an output time (nil = the
    /// playhead) and, when the monitor marked one, only the span marked.
    @ObservationIgnored var insertRecordingSourceHook: (UUID, TimeInterval?, ClosedRange<TimeInterval>?) -> Void = { _, _, _ in }
    @ObservationIgnored var cropRecording: (UUID) -> Void = { _ in }
    @ObservationIgnored var revealRecording: (UUID) -> Void = { _ in }
    @ObservationIgnored var recordingImportGeneration: UInt64 = 0
    @ObservationIgnored var requestRecordingImports: ([URL], TimeInterval?) -> Void = { _, _ in }
    /// Places a bin file as `EditorMediaPlacement` describes; installed by
    /// EditorView, which owns playback time, media duration and file import.
    @ObservationIgnored var placeMedia: (EditorMediaPlacement) -> Void = { _ in }
    /// Current playhead and program length, installed by EditorView.
    @ObservationIgnored var playheadTime: () -> TimeInterval = { 0 }
    /// Moves the playhead (set by the editor; used by lists that jump to an item).
    @ObservationIgnored var seekPlayhead: (TimeInterval) -> Void = { _ in }
    /// Shows an error banner (installed by EditorView).
    @ObservationIgnored var reportError: ((String) -> Void)?
    @ObservationIgnored var outputDuration: () -> TimeInterval = { 0 }

    func insertRecording(_ id: UUID, at time: TimeInterval? = nil,
                         sourceRange: ClosedRange<TimeInterval>? = nil) {
        insertRecordingSourceHook(id, time, sourceRange)
    }

    func placeMediaAsset(_ asset: MediaAsset, at time: TimeInterval? = nil,
                         lane: EditorDropLane = .newLayer,
                         sourceRange: ClosedRange<TimeInterval>? = nil) {
        placeMedia(EditorMediaPlacement(asset: asset, time: time, lane: lane, sourceRange: sourceRange))
    }

    func placeMediaAssetAt(_ id: UUID, _ time: TimeInterval, lane: EditorDropLane = .newLayer,
                           sourceRange: ClosedRange<TimeInterval>? = nil) {
        guard let asset = project.timeline.mediaAssets.first(where: { $0.id == id }) else { return }
        placeMediaAsset(asset, at: time, lane: lane, sourceRange: sourceRange)
    }

    /// Puts a picture/motion/video clip on a stacking layer, or an audio clip
    /// on an audio row, as the drop target says (inside the current edit).
    func assign(_ selection: EditorSelection?, to lane: EditorDropLane, in timeline: inout ProjectTimeline) {
        let lowest = (timeline.stickerClips.map(\.layerIndex) + timeline.animationClips.map(\.layerIndex)
            + timeline.videoClips.map(\.layerIndex)).min() ?? 0
        let layer: Int? = switch lane {
        case let .layer(n): n
        case .newLayer: nil
        case .newLayerBelow: lowest - 1
        default: nil
        }
        switch selection {
        case let .sticker(id):
            if let layer, let i = timeline.stickerClips.firstIndex(where: { $0.id == id }) { timeline.stickerClips[i].layerIndex = layer }
        case let .animation(id):
            if let layer, let i = timeline.animationClips.firstIndex(where: { $0.id == id }) { timeline.animationClips[i].layerIndex = layer }
        case let .videoClip(id):
            if let layer, let i = timeline.videoClips.firstIndex(where: { $0.id == id }) { timeline.videoClips[i].layerIndex = layer }
        case let .audioClip(id):
            guard let i = timeline.audioClips.firstIndex(where: { $0.id == id }) else { return }
            switch lane {
            case let .audio(n): timeline.audioClips[i].lane = n
            case .newAudio: timeline.audioClips[i].lane = (timeline.audioClips.map(\.lane).max() ?? 0) + 1
            default: break
            }
        default:
            break
        }
    }
    let sessionID: EditorSessionID
    let openingShotEffects: RecordingLens?

    private let document: ProjectDocument
    // ProjectDocument also receives external edits (including undo and
    // agent commands), so observe the document, not just our own revision.
    var project: RecorderProject {
        _ = projectRevision
        return document.project
    }
    /// EDT-079: clips picked together on the timeline (marquee or ⇧/⌘
    /// click). The inspector shows their shared properties when two or
    /// more are picked.
    var scenePresetPreviewSegmentIDs: Set<UUID>? {
        didSet { primaryHighlights.replace(with: scenePresetPreviewSegmentIDs ?? selectedPrimarySegmentIDs) }
    }
    var sceneEditingSegmentID: UUID?
    @ObservationIgnored var shortcuts = EditorShortcutMap.shared
    var groupSelection: Set<EditorSelection> = []
    /// Timeline, selection export and scene preset commands share the same
    /// membership. The workspace layout itself does not depend on membership.
    let primaryHighlights = EditorClipMembership()
    var selectedPrimarySegmentIDs: Set<UUID> = [] {
        didSet {
            if scenePresetPreviewSegmentIDs == nil { primaryHighlights.replace(with: selectedPrimarySegmentIDs) }
        }
    }

    let timelineFocus = EditorTimelineFocus()
    var selection: EditorSelection? {
        didSet {
            timelineFocus.update(selection)
            if selection != nil, timelineMarkerSelection != nil { timelineMarkerSelection = nil }
        }
        willSet {
            guard newValue != selection, interaction != nil else { return }
            resolveInteractionBeforeReplacement()
        }
    }
    private(set) var interaction: EditorInteractionDraft? {
        didSet {
            interactionBaseRevision &+= 1
            if interaction?.id != oldValue?.id { timelinePreview.clear() }
        }
    }
    let timelinePreview = EditorTimelineInteractionState()
    var trackLocks: TimelineTrackLocks { timelinePreview.locks }
    // Diagnostics can distinguish a replaced interaction base from the
    // live frames applied to visible clips. Lane packing uses the commit.
    @ObservationIgnored private(set) var interactionBaseRevision: UInt64 = 0
    /// Bumps only when `project.timeline` structurally changes on commit/load,
    /// letting `EditorTimelineView` skip O(N) deep timeline equality checks.
    private(set) var timelineRevision: UInt64 = 0

    /// Committed changes, including external edits that bypass our command stack.
    private(set) var projectRevision: UInt64 = 0
    /// Renaming the document alone leaves its picture and sound unchanged.
    private(set) var exportRevision: UInt64 = 0
    private(set) var revision: UInt64
    @ObservationIgnored private weak var undoManager: UndoManager?

    // Only the next uninterrupted click on this same slider can amend
    // the undo registered by the first click. UndoManager owns its lifetime.
    private final class SliderUndo {
        let click: UUID
        let revision: UInt64
        weak var manager: UndoManager?
        var inverse: ProjectCommand

        init(click: UUID, revision: UInt64, manager: UndoManager, inverse: ProjectCommand) {
            self.click = click
            self.revision = revision
            self.manager = manager
            self.inverse = inverse
        }
    }
    @ObservationIgnored private weak var lastSliderUndo: SliderUndo?

    @ObservationIgnored private var documentSubscription: AnyCancellable?

    init(
        sessionID: EditorSessionID = EditorSessionID(),
        document: ProjectDocument,
        selection: EditorSelection? = nil,
        undoManager: UndoManager? = nil,
        stickerLibrary: EditorStickerLibrary? = nil
    ) {
        self.stickerShelf = StickerShelfState(library: stickerLibrary)
        self.sessionID = sessionID
        self.document = document
        let timeline = document.project.timeline
        openingShotEffects = timeline.shotCreationLens == nil ? timeline.consistentShotEffects : nil
        self.selection = selection
        timelineFocus.update(selection)
        self.interaction = nil
        self.revision = 0
        self.undoManager = undoManager
        if let undoManager, undoManager.levelsOfUndo == 0 {
            undoManager.levelsOfUndo = 80
        }

        documentSubscription = document.didCommit.sink { [weak self] commit in
            guard let self else { return }
            self.endInteraction()
            // Invalidate the fast path before waking any project readers.
            self.interactionBaseRevision &+= 1
            self.projectRevision &+= 1
            if !commit.titleOnly { self.exportRevision = self.projectRevision }
            if commit.timelineChanged {
                self.pruneTimelineMembership(in: self.document.project.timeline)
                self.timelineRevision &+= 1
            }
        }
    }

    /// Ripple edits, undo and external edits can remove a member without
    /// changing the focused clip. Both the keyboard and inspector read these sets.
    private func pruneTimelineMembership(in timeline: ProjectTimeline) {
        if !selectedPrimarySegmentIDs.isEmpty {
            let ids = Set(EditorTimelineSelectionPresentation.primarySegmentIDs(in: timeline.sourceSequence))
            if !selectedPrimarySegmentIDs.isSubset(of: ids) {
                selectedPrimarySegmentIDs.formIntersection(ids)
            }
        }
        guard !timelineGroupDraft.isEmpty || !groupSelection.isEmpty else { return }
        var valid = Set(selectedPrimarySegmentIDs.map(EditorSelection.primarySegment))
        valid.formUnion(timeline.zoomClips.lazy.map { .zoom($0.id) })
        valid.formUnion(timeline.cameraMotionClips.lazy.map { .cameraMotion($0.id) })
        valid.formUnion(timeline.screenMotionClips.lazy.map { .screenMotion($0.id) })
        valid.formUnion(timeline.screenEffectClips.lazy.map { .screenEffect($0.id) })
        valid.formUnion(timeline.mosaicClips.lazy.map { .mosaic($0.id) })
        valid.formUnion(timeline.animationClips.lazy.map { .animation($0.id) })
        valid.formUnion(timeline.videoClips.lazy.map { .videoClip($0.id) })
        valid.formUnion(timeline.audioClips.lazy.map { .audioClip($0.id) })
        valid.formUnion(timeline.stickerClips.lazy.map { .sticker($0.id) })
        valid.formUnion(timeline.subtitleCues.lazy.map { .subtitle($0.id) })
        if !timelineGroupDraft.isSubset(of: valid) { timelineGroupDraft.formIntersection(valid) }
        if !groupSelection.isSubset(of: valid) { groupSelection.formIntersection(valid) }
    }


    /// Render this value while a gesture is active; serialize `project` only.
    var previewProject: RecorderProject {
        timelinePreview.project(for: interaction?.id) ?? interactionBaseProject
    }

    var interactionBaseProject: RecorderProject { interaction?.previewProject ?? project }

    var sceneEditingProject: RecorderProject { project.sceneProject(forSegmentID: sceneEditingSegmentID) }
    var sceneEditingPreviewProject: RecorderProject { previewProject.sceneProject(forSegmentID: sceneEditingSegmentID) }

    func attachUndoManager(_ manager: UndoManager?) {
        guard undoManager !== manager else { return }
        detachUndoManager()
        if let manager, manager.levelsOfUndo == 0 {
            manager.levelsOfUndo = 80
        }
        undoManager = manager
    }

    /// The application keeps one window-level UndoManager while editor stores
    /// are session-scoped. Remove this store's actions before SwiftUI releases
    /// it so UndoManager can never dispatch to a target from an older project.
    func detachUndoManager() {
        undoManager?.removeAllActions(withTarget: self)
        undoManager = nil
    }

    func beginInteraction(
        tool: EditorTool,
        selection: EditorSelection,
        commandScope: EditorInteractionCommandScope = .selection,
        replacementPolicy: EditorInteractionReplacementPolicy = .cancel
    ) {
        // Beginning a second gesture is an explicit replacement, even when it
        // targets the same selection. A stale preview must never become the
        // baseline of a newer gesture.
        resolveInteractionBeforeReplacement()
        self.selection = selection
        interaction = EditorInteractionDraft(
            tool: tool,
            selection: selection,
            commandScope: commandScope,
            replacementPolicy: replacementPolicy,
            project: project
        )
        let editsScene: Bool = switch commandScope {
        case .canvas, .camera, .cursor, .motion: true
        case .selection: selection == .screen || selection == .camera || selection == .cursor || selection == .canvas
        default: false
        }
        if editsScene, let id = sceneEditingSegmentID, project.timeline.recordingSegment(id: id) != nil {
            interaction?.sceneSegmentID = id
        }
    }

    /// Idempotent begin used by controls whose first value callback can arrive
    /// immediately before or after SwiftUI's `onEditingChanged(true)` callback.
    @discardableResult
    func beginContinuousInteraction(
        commandScope: EditorInteractionCommandScope,
        selection requestedSelection: EditorSelection? = nil,
        commitsWhenReplacedAs actionName: String? = nil
    ) -> Bool {
        let resolvedSelection = requestedSelection ?? selection ?? commandScope.fallbackSelection
        let replacementPolicy = actionName.map(EditorInteractionReplacementPolicy.commit(actionName:)) ?? .cancel
        if var interaction,
           interaction.commandScope == commandScope,
           interaction.selection == resolvedSelection {
            // A setter may create the same continuous interaction immediately
            // before SwiftUI delivers its editing callback. Upgrade the shared
            // draft instead of cancelling its first preview value.
            if case .commit = replacementPolicy,
               interaction.replacementPolicy != replacementPolicy {
                interaction.replacementPolicy = replacementPolicy
                self.interaction = interaction
            }
            return true
        }
        beginInteraction(
            tool: .select,
            selection: resolvedSelection,
            commandScope: commandScope,
            replacementPolicy: replacementPolicy
        )
        return true
    }

    /// Text drafts autosave only while valid. Keep their last valid preview,
    /// but cancel it if another window or control takes over an invalid draft.
    func setContinuousInteractionReplacementPolicy(
        commandScope: EditorInteractionCommandScope,
        selection requestedSelection: EditorSelection? = nil,
        commitsWhenReplacedAs actionName: String?
    ) {
        let resolvedSelection = requestedSelection ?? selection ?? commandScope.fallbackSelection
        guard var draft = interaction,
              draft.commandScope == commandScope,
              draft.selection == resolvedSelection else { return }
        let policy = actionName.map(EditorInteractionReplacementPolicy.commit(actionName:)) ?? .cancel
        guard draft.replacementPolicy != policy else { return }
        draft.replacementPolicy = policy
        interaction = draft
    }

    /// Starts a preview-canvas gesture without collapsing motion targets into
    /// their inspector tab. The same interaction draft and command reducer are
    /// used for base styles and timeline motion clips.
    @discardableResult
    func beginCanvasInteraction(
        scope: EditorCanvasEditScope,
        operation: EditorCanvasInteractionOperation
    ) -> Bool {
        guard let selection = scope.selection,
              let tool = scope.tool(for: operation),
              scope.position(in: project) != nil,
              scope.scale(in: project) != nil
        else { return false }
        // A title uses the screen transform but must stay selected as the
        // same clip, including the text and sound controls in its inspector.
        if scope == .screen(.base), let id = sceneEditingSegmentID,
           self.selection == .primarySegment(id), project.timeline.recordingSegment(id: id)?.media != nil {
            beginInteraction(tool: tool, selection: .primarySegment(id), commandScope: .canvas)
        } else {
            beginInteraction(tool: tool, selection: selection)
        }
        return true
    }

    func updateCanvasPosition(
        _ position: NormalizedPoint,
        scope: EditorCanvasEditScope
    ) {
        updateLivePreviewInteraction(domains: [.visual, .inspector]) { project in
            _ = scope.setPosition(position, in: &project)
        }
    }

    func updateCanvasScale(_ scale: Double, scope: EditorCanvasEditScope) {
        updateLivePreviewInteraction(domains: [.visual, .inspector]) { project in
            _ = scope.setScale(scale, in: &project)
        }
    }

    private func updateLivePreviewInteraction(
        domains: EditorPreviewDomains,
        _ update: (inout RecorderProject) -> Void
    ) {
        guard let draft = interaction else { return }
        if let id = draft.sceneSegmentID {
            timelinePreview.update(id: draft.id, base: draft.previewProject, domains: domains) { project in
                var presented = project.sceneProject(forSegmentID: id)
                update(&presented)
                project = Self.storingSceneEdit(presented, in: project, segmentID: id)
            }
        } else {
            timelinePreview.update(id: draft.id, base: draft.previewProject, domains: domains, update)
        }
    }

    func updateInteraction(_ update: (inout RecorderProject) -> Void) {
        guard var draft = interaction else { return }
        let before = previewProject
        let previousAspect = before.canvas.aspectRatio
        let previousCustomAspect = before.canvas.customAspectRatio
        // Compute the next preview once so we only wake the preview channels
        // whose domain actually changed (visual vs timeline vs audio).
        var next = before
        if let id = draft.sceneSegmentID {
            var presented = next.sceneProject(forSegmentID: id)
            update(&presented)
            next = Self.storingSceneEdit(presented, in: next, segmentID: id)
        } else {
            update(&next)
        }
        let sequenceChanged = next.timeline.sourceSequence != before.timeline.sourceSequence
        let sequenceStructureChanged = sequenceChanged
            && !next.timeline.sourceSequence.matchesStructure(of: before.timeline.sourceSequence)
        let mixChanged = next.timeline.audioClips != before.timeline.audioClips
            || next.timeline.primarySegmentAudioOverrides != before.timeline.primarySegmentAudioOverrides
        let audioChanged = next.audio != before.audio || mixChanged || sequenceStructureChanged
        let subtitleStyleChanged = next.timeline.subtitleStyle != before.timeline.subtitleStyle
        let sceneStyleChanged = sequenceChanged && !sequenceStructureChanged
        let timelineChanged: Bool = {
            if next.zoomAnimations != before.zoomAnimations { return true }
            if next.timeline == before.timeline { return false }
            if subtitleStyleChanged || sceneStyleChanged {
                var normalized = next.timeline
                if subtitleStyleChanged { normalized.subtitleStyle = before.timeline.subtitleStyle }
                if sceneStyleChanged { normalized.sourceSequence = before.timeline.sourceSequence }
                return normalized != before.timeline
            }
            return true
        }()
        let visualTimelineChanged: Bool = {
            guard timelineChanged && mixChanged else { return timelineChanged }
            var visual = next.timeline
            visual.audioClips = before.timeline.audioClips
            visual.primarySegmentAudioOverrides = before.timeline.primarySegmentAudioOverrides
            return visual != before.timeline
        }()
        let visualChanged = next.canvas != before.canvas
            || next.cursorStyle != before.cursorStyle
            || next.camera != before.camera
            || next.motion != before.motion
            || subtitleStyleChanged
            || sceneStyleChanged
            || next.openingSequence != before.openingSequence
            || visualTimelineChanged
        var domains: EditorPreviewDomains = [.inspector]
        if visualChanged { domains.insert(.visual) }
        if timelineChanged { domains.insert(.timeline) }
        if audioChanged { domains.insert(.audio) }

        let accepted = timelinePreview.update(id: draft.id, base: draft.previewProject, domains: domains) { project in
            project = next
        }
        guard accepted else { return }
        if next.canvas.aspectRatio != previousAspect
            || next.canvas.customAspectRatio != previousCustomAspect {
            draft.previewProject = next
            timelinePreview.clear()
            interaction = draft
        }
    }

    func updateTimelineInteraction(affectsCanvas: Bool = true, updatesTimeline: Bool = true,
                                   _ update: (inout RecorderProject) -> Void) {
        guard let draft = interaction else { return }
        var domains: EditorPreviewDomains = [.inspector]
        if affectsCanvas { domains.insert(.visual) }
        if updatesTimeline { domains.insert(.timeline) }
        timelinePreview.update(id: draft.id, base: draft.previewProject, domains: domains, update)
    }

    func cancelInteraction() {
        endInteraction()
    }

    /// Resolves transient editor state before work outside the current gesture
    /// lifecycle (for example export or window deactivation). Autosaving text
    /// and color inputs commit; interrupted positional gestures cancel.
    @discardableResult
    func prepareForExternalAction(
        _ action: EditorExternalAction
    ) -> EditorExternalActionPreparation {
        guard let interaction else { return .ready }
        // Text/color edits already promise autosave when focus moves. Apply
        // that same policy before sleep/export; only unfinished drags cancel.
        if case .commit = interaction.replacementPolicy {
            resolveInteractionBeforeReplacement()
            return .committedDraft
        }
        switch action.interactionPolicy {
        case .cancel:
            endInteraction()
            return .cancelledDraft
        }
    }

    @discardableResult
    func commitInteraction(actionName: String? = nil) throws -> Bool {
        guard var draft = interaction else { return false }
        draft.previewProject = previewProject
        guard let command = try ProjectCommand.committing(draft) else {
            endInteraction()
            return false
        }
        try perform(command, actionName: actionName)
        return true
    }

    func perform(_ command: ProjectCommand, actionName: String? = nil) throws {
        let name = actionName ?? command.defaultActionName
        if try publishInkChangesIfNeeded(command, actionName: name) { return }
        try apply(command, actionName: name, registersUndo: true)
    }

    /// Applies several independently prepared domain commands as one document
    /// publication and one undo step. `ProjectReducer` owns failure atomicity.
    func performBatch(
        _ commands: [ProjectCommand?],
        actionName: String
    ) throws {
        guard let command = ProjectCommand.batching(commands) else { return }
        try perform(command, actionName: actionName)
    }


    @TaskLocal static var isAgentMutation = false

    private struct UndoBatchSnapshot {
        var project: RecorderProject
        var selection: EditorSelection?
    }

    private struct AgentUndoBatchState {
        var hasAgentEdit = false
        var hasOtherEdit = false
        var project: RecorderProject
        var selection: EditorSelection?
        let actionName: String
    }

    /// Short synchronous UI batch (for example multi-selection delete or media drop).
    @ObservationIgnored private var undoBatchStart: UndoBatchSnapshot?
    /// Long-lived AI turn batch (`EDT-054`): coalesces AI tool mutations
    /// (`Self.isAgentMutation == true`) into one undo step while keeping manual
    /// user edits and undo/redo independent.
    @ObservationIgnored private var agentUndoBatch: AgentUndoBatchState?

    /// A result card may restore a full snapshot only for an uninterrupted agent turn.
    var agentBatchHasEdits: Bool { agentUndoBatch?.hasAgentEdit == true }
    var canRestoreAgentBatch: Bool {
        agentBatchHasEdits && agentUndoBatch?.hasOtherEdit == false && interaction == nil && undoBatchStart == nil
    }

    var hasPendingAgentUndoChanges: Bool {
        guard let batch = agentUndoBatch else { return false }
        return batch.project != project
    }

    var pendingAgentUndoActionName: String? {
        hasPendingAgentUndoChanges ? agentUndoBatch?.actionName : nil
    }

    func beginUndoBatch() {
        guard undoBatchStart == nil else { return }
        let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
        undoBatchStart = UndoBatchSnapshot(project: project, selection: safeSelection)
    }

    func endUndoBatch(actionName: String) {
        guard let start = undoBatchStart else { return }
        undoBatchStart = nil
        guard start.project != project else { return }
        if agentUndoBatch != nil && Self.isAgentMutation {
            return
        }
        if agentUndoBatch != nil {
            flushAgentUndoBatch(upTo: start.project)
        }
        if let undoManager {
            let inverse = ProjectCommand.replaceProject(before: start.project, after: project).inverse
            let restoredSelection = start.selection
            registerDiscreteUndoGroup(on: undoManager, actionName: actionName) { store in
                store.performFromUndo(
                    inverse,
                    actionName: actionName,
                    restoredSelection: restoredSelection
                )
            }
        }
        if agentUndoBatch != nil {
            let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
            agentUndoBatch?.project = project
            agentUndoBatch?.selection = safeSelection
        }
        revision &+= 1
    }

    func beginAgentUndoBatch(actionName: String) {
        if agentUndoBatch != nil {
            endAgentUndoBatch()
        }
        let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
        agentUndoBatch = AgentUndoBatchState(
            project: project,
            selection: safeSelection,
            actionName: actionName
        )
    }

    func prepareForUserUndoOrRedo() {
        flushAgentUndoBatch(upTo: project)
    }

    func endAgentUndoBatch() {
        guard agentUndoBatch != nil else { return }
        let flushed = hasPendingAgentUndoChanges
        flushAgentUndoBatch(upTo: project)
        agentUndoBatch = nil
        if flushed {
            revision &+= 1
        }
    }

    private func flushAgentUndoBatch(upTo targetProject: RecorderProject) {
        guard let batch = agentUndoBatch, batch.project != targetProject else { return }
        let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
        agentUndoBatch?.project = targetProject
        agentUndoBatch?.selection = safeSelection
        guard let undoManager else { return }
        let inverse = ProjectCommand.replaceProject(before: batch.project, after: targetProject).inverse
        let actionName = batch.actionName
        let restoredSelection = batch.selection
        registerDiscreteUndoGroup(on: undoManager, actionName: actionName) { store in
            store.performFromUndo(
                inverse,
                actionName: actionName,
                restoredSelection: restoredSelection
            )
        }
    }

    private func registerDiscreteUndoGroup(
        on undoManager: UndoManager,
        actionName: String,
        handler: @escaping (EditorStore) -> Void
    ) {
        if undoManager.groupingLevel == 0 {
            let savedGroupsByEvent = undoManager.groupsByEvent
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
            defer {
                undoManager.endUndoGrouping()
                undoManager.groupsByEvent = savedGroupsByEvent
            }
            undoManager.registerUndo(withTarget: self, handler: handler)
            undoManager.setActionName(actionName)
        } else {
            undoManager.registerUndo(withTarget: self, handler: handler)
            undoManager.setActionName(actionName)
        }
    }

    func replaceTimeline(
        with timeline: ProjectTimeline,
        actionName: String? = nil
    ) throws {
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else { return }
        try perform(command, actionName: actionName)
    }

    func apply(
        _ command: ProjectCommand,
        actionName: String,
        registersUndo: Bool,
        restoresSelection: Bool = false,
        restoredSelection: EditorSelection? = nil,
        beforePublish: () throws -> Void = {}
    ) throws {
        // Crop is a transient tool, not a restorable document selection.
        // Undoing its command must return to screen settings without leaving
        // a stale crop header or hiding the frame subnavigation.
        let projectBeforeApply = project
        let selectionBeforeApply: EditorSelection? = selection == .crop ? .screen : selection
        var appliedCommand = command
        var nextProject = project
        try ProjectReducer.apply(command, to: &nextProject)

        // Protect whole commands, including linked changes and agent batches.
        // Explicit undo/redo restores an existing snapshot in its entirety.
        if !restoresSelection, let track = trackLocks.firstConflict(from: projectBeforeApply, to: nextProject) {
            endInteraction()
            throw LockedTimelineEdit(track: track)
        }

        // A media loader may return after its assistant turn was stopped.
        // Check before publishing resources or starting a new undo entry.
        if Self.isAgentMutation && !restoresSelection { try Task.checkCancellation() }
        // Publish external resources (clipboard or title art) after validation
        // and track checks succeed. Nothing below this point can throw.
        try beforePublish()

        if !restoresSelection,
           case let .sticker(id) = selectionBeforeApply,
           let previousSticker = project.timeline.stickerClips.first(
               where: { $0.id == id }
           ),
           let updatedSticker = nextProject.timeline.stickerClips.first(
               where: { $0.id == id }
           ), previousSticker.titleCard == nil, updatedSticker.titleCard == nil,
           previousSticker.design == nil, updatedSticker.design == nil {
            AppPreferences.rememberStickerCreationDefaultsIfChanged(
                before: previousSticker,
                after: updatedSticker
            )
        }

        if !restoresSelection,
           case let .zoom(id) = selectionBeforeApply,
           let previousZoom = project.zoomAnimations.first(where: { $0.id == id }),
           let updatedZoom = nextProject.zoomAnimations.first(where: { $0.id == id }),
           abs(previousZoom.scale - updatedZoom.scale) > 0.000_001 {
            // The creation default is part of the same reversible edit. Undo
            // replays this command without remembering a fresh global value.
            let beforeMotion = nextProject.motion
            if beforeMotion.defaultZoomScale != updatedZoom.scale {
                var afterMotion = beforeMotion
                afterMotion.defaultZoomScale = updatedZoom.scale
                let defaults = ProjectCommand.replaceMotion(before: beforeMotion, after: afterMotion)
                try ProjectReducer.apply(defaults, to: &nextProject)
                appliedCommand = .batch([command, defaults])
            }
            AppPreferences.rememberZoomCreationScale(updatedZoom.scale)
        }

        if !restoresSelection,
           case let .screenMotion(id) = selectionBeforeApply,
           project.timeline.sourceSequence == nextProject.timeline.sourceSequence,
           let previous = project.timeline.screenMotionClips.first(where: { $0.id == id }),
           let updated = nextProject.timeline.screenMotionClips.first(where: { $0.id == id }) {
            let style = ScreenMotionCreationStyle(clip: updated)
            if style.isValid, style != ScreenMotionCreationStyle(clip: previous) {
                let before = nextProject.motion
                var after = before
                after.defaultScreenMotion = style
                let defaults = ProjectCommand.replaceMotion(before: before, after: after)
                try ProjectReducer.apply(defaults, to: &nextProject)
                appliedCommand = .batch([appliedCommand, defaults])
                AppPreferences.rememberScreenMotionCreationStyle(style)
            }
        }

        // Keep the bin change in the same undo operation as the new media.
        // Replaying undo/redo must restore the exact names and folder IDs.
        if !restoresSelection, Self.isAgentMutation || !nextProject.timeline.mediaFolders.folders.isEmpty,
           project.timeline.mediaAssets != nextProject.timeline.mediaAssets
            || project.additionalSources != nextProject.additionalSources
            || (project.media == nil) != (nextProject.media == nil) {
            let before = nextProject.timeline
            nextProject.reconcileMediaFolders(previous: project, fromAgent: Self.isAgentMutation)
            if before.mediaFolders != nextProject.timeline.mediaFolders {
                appliedCommand = .batch([appliedCommand, .replaceTimeline(before: before, after: nextProject.timeline)])
            }
        }

        // End the preview transaction before publishing the persisted snapshot,
        // so observers can never render a new project through an old draft.
        endInteraction()
        if agentUndoBatch != nil {
            if Self.isAgentMutation && undoManager?.isUndoing != true && undoManager?.isRedoing != true {
                agentUndoBatch?.hasAgentEdit = true
            } else {
                agentUndoBatch?.hasOtherEdit = true
            }
        }
        document.replace(with: nextProject)
        if restoresSelection {
            selection = restoredSelection
        }

        let isUndoOrRedo = undoManager?.isUndoing == true || undoManager?.isRedoing == true
        if isUndoOrRedo {
            if registersUndo, let undoManager {
                let inverse = appliedCommand.inverse
                undoManager.registerUndo(withTarget: self) { store in
                    store.performFromUndo(
                        inverse,
                        actionName: actionName,
                        restoredSelection: selectionBeforeApply
                    )
                }
                undoManager.setActionName(actionName)
            }
            if agentUndoBatch != nil {
                let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
                agentUndoBatch?.project = nextProject
                agentUndoBatch?.selection = safeSelection
            }
        } else if undoBatchStart != nil {
            // Short synchronous UI batch registers one combined undo in endUndoBatch.
        } else if agentUndoBatch != nil {
            if Self.isAgentMutation {
                // Coalesce into the active AI turn's undo batch.
            } else if registersUndo {
                flushAgentUndoBatch(upTo: projectBeforeApply)
                if let undoManager {
                    let inverse = appliedCommand.inverse
                    undoManager.registerUndo(withTarget: self) { store in
                        store.performFromUndo(
                            inverse,
                            actionName: actionName,
                            restoredSelection: selectionBeforeApply
                        )
                    }
                    undoManager.setActionName(actionName)
                }
                let safeSelection: EditorSelection? = selection == .crop ? .screen : selection
                agentUndoBatch?.project = nextProject
                agentUndoBatch?.selection = safeSelection
            }
        } else if registersUndo, let undoManager, let click = EditorSlider.clickID {
            if let previous = lastSliderUndo, previous.click == click, previous.manager === undoManager,
               previous.revision == revision, let combined = ProjectCommand.batching([appliedCommand.inverse, previous.inverse]) {
                previous.inverse = combined
                lastSliderUndo = nil
            } else {
                let undo = SliderUndo(click: click, revision: revision &+ 1, manager: undoManager, inverse: appliedCommand.inverse)
                lastSliderUndo = undo
                undoManager.registerUndo(withTarget: self) { store in
                    store.performFromUndo(undo.inverse, actionName: actionName, restoredSelection: selectionBeforeApply)
                }
                undoManager.setActionName(actionName)
            }
        } else if registersUndo, let undoManager {
            let inverse = appliedCommand.inverse
            undoManager.registerUndo(withTarget: self) { store in
                store.performFromUndo(
                    inverse,
                    actionName: actionName,
                    restoredSelection: selectionBeforeApply
                )
            }
            undoManager.setActionName(actionName)
        }

        revision &+= 1
    }

    private func performFromUndo(
        _ command: ProjectCommand,
        actionName: String,
        restoredSelection: EditorSelection?
    ) {
        do {
            try apply(
                command,
                actionName: actionName,
                registersUndo: true,
                restoresSelection: true,
                restoredSelection: restoredSelection
            )
        } catch {
            assertionFailure("Undo command failed: \(error)")
        }
    }

    private func endInteraction() {
        guard interaction != nil else { return }
        interaction = nil
    }

    /// Selection changes and new gestures must not silently discard controls
    /// whose UI promises automatic saving. Other transient canvas gestures
    /// retain the existing cancellation behavior.
    private func resolveInteractionBeforeReplacement() {
        guard let interaction else { return }
        switch interaction.replacementPolicy {
        case .cancel:
            endInteraction()
        case let .commit(actionName):
            do {
                _ = try commitInteraction(actionName: actionName)
            } catch let error as LockedTimelineEdit {
                endInteraction()
                trackLocks.showNotice?(error.localizedDescription)
            } catch {
                endInteraction()
                assertionFailure("Failed to preserve interaction before replacement: \(error)")
            }
        }
    }
}
