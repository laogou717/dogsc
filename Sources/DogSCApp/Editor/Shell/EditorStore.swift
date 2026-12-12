import AppKit
import Combine
import Foundation
import RecorderCore


// MARK: - Editor store

@MainActor
final class EditorStore: ObservableObject {
    /// EDT-054: places a bin asset at the playhead; installed by EditorView,
    /// which owns playback time, media duration and project file import.
    @Published var mediaRevealID: UUID?
    let canvasParameter = CanvasParameterFeedback()
    /// Active direct mask-framing mode on the monitor camera bubble; mirrored
    /// by the right inspector to auto-expand the "蒙版内取景" disclosure.
    @Published var isCameraMaskFramingActive = false
    /// Library keyboard commands must not delete/copy the last timeline selection.
    var mediaLibraryHasKeyboardFocus = false
    var isRemovingProjectMedia = false
    var recordingDurations: () -> [UUID: TimeInterval] = { [:] }
    /// Inserts a recording into the main track: at an output time (nil = the
    /// playhead) and, when the monitor marked one, only the span marked.
    var insertRecordingSourceHook: (UUID, TimeInterval?, ClosedRange<TimeInterval>?) -> Void = { _, _, _ in }
    var cropRecording: (UUID) -> Void = { _ in }
    var revealRecording: (UUID) -> Void = { _ in }
    var recordingImportGeneration: UInt64 = 0
    var requestRecordingImports: ([URL], TimeInterval?) -> Void = { _, _ in }
    /// Places a bin file as `EditorMediaPlacement` describes; installed by
    /// EditorView, which owns playback time, media duration and file import.
    var placeMedia: (EditorMediaPlacement) -> Void = { _ in }
    /// Current playhead and program length, installed by EditorView.
    var playheadTime: () -> TimeInterval = { 0 }
    /// Moves the playhead (set by the editor; used by lists that jump to an item).
    var seekPlayhead: (TimeInterval) -> Void = { _ in }
    /// Shows an error banner (installed by EditorView).
    var reportError: ((String) -> Void)?
    var outputDuration: () -> TimeInterval = { 0 }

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

    private let document: ProjectDocument
    var project: RecorderProject { document.project }
    /// EDT-079: clips picked together on the timeline (marquee or ⇧/⌘
    /// click). The inspector shows their shared properties when two or
    /// more are picked.
    @Published var scenePresetPreviewSegmentIDs: Set<UUID>?
    @Published var sceneEditingSegmentID: UUID?
    /// The clip appearance edits are routed *through* while an appearance page
    /// is open and something else is selected (the canvas, the camera bubble).
    /// The timeline marks it so the edit always has a visible target; it is
    /// deliberately not `selection`, which stays what the user picked.
    @Published var sceneEditingMarkerSegmentID: UUID?
    @Published var groupSelection: Set<EditorSelection> = []

    @Published var selection: EditorSelection? {
        willSet {
            guard newValue != selection, interaction != nil else { return }
            resolveInteractionBeforeReplacement()
        }
    }
    @Published private(set) var interaction: EditorInteractionDraft? {
        didSet {
            if interaction?.id != oldValue?.id { timelinePreview.clear() }
            previewRevision &+= 1
        }
    }
    let timelinePreview = EditorTimelineInteractionState()
    /// Bumps whenever `previewProject` may have changed: a draft update or a
    /// committed document change. Lets derived caches skip deep comparisons.
    private(set) var previewRevision: UInt64 = 0
    /// Bumps only when `project.timeline` structurally changes on commit/load,
    /// letting `EditorTimelineView` skip O(N) deep timeline equality checks.
    private(set) var timelineRevision: UInt64 = 0
    private var lastCommittedTimeline: ProjectTimeline

    private(set) var revision: UInt64
    private weak var undoManager: UndoManager?
    private var documentSubscriptions = Set<AnyCancellable>()

    init(
        sessionID: EditorSessionID = EditorSessionID(),
        document: ProjectDocument,
        selection: EditorSelection? = nil,
        undoManager: UndoManager? = nil
    ) {
        self.sessionID = sessionID
        self.document = document
        self.lastCommittedTimeline = document.project.timeline
        self.selection = selection
        self.interaction = nil
        self.revision = 0
        self.undoManager = undoManager
        if let undoManager, undoManager.levelsOfUndo == 0 {
            undoManager.levelsOfUndo = 80
        }

        document.objectWillChange
            .sink { [weak self] in
                self?.previewRevision &+= 1
                self?.objectWillChange.send()
            }
            .store(in: &documentSubscriptions)
        document.$project
            .dropFirst()
            .sink { [weak self] updated in
                guard let self else { return }
                if updated.timeline != self.lastCommittedTimeline {
                    self.lastCommittedTimeline = updated.timeline
                    self.timelineRevision &+= 1
                }
                if self.interaction != nil {
                    self.endInteraction()
                }
            }
            .store(in: &documentSubscriptions)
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
        beginInteraction(tool: tool, selection: selection)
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
        previewRevision &+= 1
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
        let audioChanged = next.audio != before.audio
            || next.timeline.audioClips != before.timeline.audioClips
            || sequenceStructureChanged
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
        let visualChanged = next.canvas != before.canvas
            || next.camera != before.camera
            || next.motion != before.motion
            || subtitleStyleChanged
            || sceneStyleChanged
            || next.openingSequence != before.openingSequence
            || timelineChanged
        var domains: EditorPreviewDomains = [.inspector]
        if visualChanged { domains.insert(.visual) }
        if timelineChanged { domains.insert(.timeline) }
        if audioChanged { domains.insert(.audio) }

        timelinePreview.update(id: draft.id, base: draft.previewProject, domains: domains) { project in
            project = next
        }
        previewRevision &+= 1
        if next.canvas.aspectRatio != previousAspect
            || next.canvas.customAspectRatio != previousCustomAspect {
            draft.previewProject = next
            timelinePreview.clear()
            interaction = draft
        }
    }

    func updateTimelineInteraction(_ update: (inout RecorderProject) -> Void) {
        guard let draft = interaction else { return }
        timelinePreview.update(
            id: draft.id,
            base: draft.previewProject,
            domains: [.visual, .timeline, .inspector],
            update
        )
        previewRevision &+= 1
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
        try apply(command, actionName: actionName ?? command.defaultActionName, registersUndo: true)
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
    private var undoBatchStart: UndoBatchSnapshot?
    /// Long-lived AI turn batch (`EDT-054`): coalesces AI tool mutations
    /// (`Self.isAgentMutation == true`) into one undo step while keeping manual
    /// user edits and undo/redo independent.
    private var agentUndoBatch: AgentUndoBatchState?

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
        restoredSelection: EditorSelection? = nil
    ) throws {
        // Crop is a transient tool, not a restorable document selection.
        // Undoing its command must return to screen settings without leaving
        // a stale crop header or hiding the frame subnavigation.
        let projectBeforeApply = project
        let selectionBeforeApply: EditorSelection? = selection == .crop ? .screen : selection
        var appliedCommand = command
        var nextProject = project
        try ProjectReducer.apply(command, to: &nextProject)

        if !restoresSelection,
           case let .sticker(id) = selectionBeforeApply,
           let previousSticker = project.timeline.stickerClips.first(
               where: { $0.id == id }
           ),
           let updatedSticker = nextProject.timeline.stickerClips.first(
               where: { $0.id == id }
           ) {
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
            } catch {
                endInteraction()
                assertionFailure("Failed to preserve interaction before replacement: \(error)")
            }
        }
    }
}
