import Foundation
import RecorderCore

// MARK: - Editor session state

/// Identifies one open editor session independently from the project on disk.
struct EditorSessionID: RawRepresentable, Hashable, Codable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum EditorAudioTrack: String, CaseIterable, Codable, Hashable, Sendable {
    case system
    case microphone
}

/// The single source of truth for what the inspector and canvas are editing.
enum EditorSelection: Equatable, Hashable, Sendable {
    case canvas
    case screen
    case primarySegment(UUID)
    case keyboard(KeyboardHintClip.ID)
    case crop
    case zoomTrack
    case zoom(UUID)
    case screenMotionTrack
    case screenMotion(UUID)
    case cursor
    case camera
    case cameraMotion(UUID)
    case audio(EditorAudioTrack)
    case screenEffect(UUID)
    case mosaic(UUID)
    case sticker(UUID)
    case animation(UUID)
    case audioClip(UUID)
    case subtitle(UUID)
    case videoClip(UUID)
}

enum EditorTool: String, CaseIterable, Codable, Sendable {
    case select
    case crop
    case moveScreen
    case scaleScreen
    case editZoom
    case editScreenMotion
    case moveCamera
    case resizeCamera
    case editCameraMotion
}

/// Selects the persisted command domain for one interaction without changing
/// the user's precise UI selection. Most gestures commit through `.selection`;
/// Inspector controls use an explicit domain when the visible tab and edited
/// value differ (for example global motion settings inside the Zoom tab).
enum EditorInteractionCommandScope: Equatable, Hashable, Sendable {
    case selection
    /// A timeline drag can adjust both linked tracks and adjacent returns.
    case motionTiming
    case project
    case canvas
    case camera
    case audio
    case cursor
    case motion

    var fallbackSelection: EditorSelection {
        switch self {
        case .selection, .project, .canvas: return .canvas
        case .camera: return .camera
        case .audio: return .audio(.system)
        case .cursor: return .cursor
        case .motion: return .zoomTrack
        case .motionTiming: return .screenMotionTrack
        }
    }
}

/// Determines what happens when another selection or gesture replaces an
/// unfinished interaction. Direct-manipulation gestures remain cancellable;
/// controls such as the color picker can explicitly preserve their last live
/// preview as one undoable command.
enum EditorInteractionReplacementPolicy: Equatable, Sendable {
    case cancel
    case commit(actionName: String)
}

/// Exact domain edited by direct manipulation on the preview canvas.
///
/// Inspector tabs are presentation routing only: both `.screen` and
/// `.screenMotion` appear in the Screen tab, but they must never write to the
/// same model field. Keeping this typed scope beside `EditorSelection` makes
/// that distinction survive all the way from hit testing to the command
/// reducer.
enum EditorCanvasEditScope: Equatable, Hashable, Sendable {
    enum Screen: Equatable, Hashable, Sendable {
        case base
        case motion(UUID)
    }

    enum Camera: Equatable, Hashable, Sendable {
        case base
        case motion(UUID)
    }

    case screen(Screen)
    case camera(Camera)
    case unavailable

    init(selection: EditorSelection?) {
        switch selection {
        case .screen:
            self = .screen(.base)
        case let .screenMotion(id):
            self = .screen(.motion(id))
        case .camera:
            self = .camera(.base)
        case let .cameraMotion(id):
            self = .camera(.motion(id))
        default:
            self = .unavailable
        }
    }

    var isCameraMotion: Bool {
        if case .camera(.motion) = self { return true }
        return false
    }

    var selection: EditorSelection? {
        switch self {
        case .screen(.base): return .screen
        case let .screen(.motion(id)): return .screenMotion(id)
        case .camera(.base): return .camera
        case let .camera(.motion(id)): return .cameraMotion(id)
        case .unavailable: return nil
        }
    }

    func tool(for operation: EditorCanvasInteractionOperation) -> EditorTool? {
        switch (self, operation) {
        case (.screen(.base), .move): return .moveScreen
        case (.screen(.base), .resize): return .scaleScreen
        case (.screen(.motion), _): return .editScreenMotion
        case (.camera(.base), .move): return .moveCamera
        case (.camera(.base), .resize): return .resizeCamera
        case (.camera(.motion), _): return .editCameraMotion
        case (.unavailable, _): return nil
        }
    }

    func position(in project: RecorderProject) -> NormalizedPoint? {
        switch self {
        case .screen(.base):
            return project.canvas.contentPosition
        case let .screen(.motion(id)):
            return project.timeline.screenMotionClips.first { $0.id == id }?.target.position
        case .camera(.base):
            return project.camera.position
        case let .camera(.motion(id)):
            return project.timeline.cameraMotionClips.first { $0.id == id }?.target.position
        case .unavailable:
            return nil
        }
    }

    func scale(in project: RecorderProject) -> Double? {
        switch self {
        case .screen(.base):
            return project.canvas.contentScale
        case let .screen(.motion(id)):
            return project.timeline.screenMotionClips.first { $0.id == id }?.target.scale
        case .camera(.base):
            return project.camera.size
        case let .camera(.motion(id)):
            return project.timeline.cameraMotionClips.first { $0.id == id }?.target.size
        case .unavailable:
            return nil
        }
    }

    @discardableResult
    func setPosition(_ position: NormalizedPoint, in project: inout RecorderProject) -> Bool {
        switch self {
        case .screen(.base):
            project.canvas.contentPosition = position
        case let .screen(.motion(id)):
            guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == id })
            else { return false }
            project.timeline.screenMotionClips[index].target.position = position
        case .camera(.base):
            project.camera.position = position
        case let .camera(.motion(id)):
            guard let index = project.timeline.cameraMotionClips.firstIndex(where: { $0.id == id })
            else { return false }
            project.timeline.cameraMotionClips[index].target.position = position
        case .unavailable:
            return false
        }
        return true
    }

    @discardableResult
    func setScale(_ scale: Double, in project: inout RecorderProject) -> Bool {
        switch self {
        case .screen(.base):
            project.canvas.contentScale = scale
        case let .screen(.motion(id)):
            guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == id })
            else { return false }
            project.timeline.screenMotionClips[index].target.scale = scale
        case .camera(.base):
            project.camera.size = scale
        case let .camera(.motion(id)):
            guard let index = project.timeline.cameraMotionClips.firstIndex(where: { $0.id == id })
            else { return false }
            project.timeline.cameraMotionClips[index].target.size = scale
        case .unavailable:
            return false
        }
        return true
    }
}

enum EditorCanvasInteractionOperation: Equatable, Hashable, Sendable {
    case move
    case resize
}

/// Gesture edits live here until mouse-up. The persisted project is only
/// changed once, when the draft is committed as an atomic command.
struct EditorInteractionDraft: Equatable, Sendable {
    let id: UUID
    let tool: EditorTool
    let selection: EditorSelection
    let commandScope: EditorInteractionCommandScope
    var replacementPolicy: EditorInteractionReplacementPolicy
    let baselineProject: RecorderProject
    var previewProject: RecorderProject
    var sceneSegmentID: UUID?

    init(
        id: UUID = UUID(),
        tool: EditorTool,
        selection: EditorSelection,
        commandScope: EditorInteractionCommandScope = .selection,
        replacementPolicy: EditorInteractionReplacementPolicy = .cancel,
        project: RecorderProject
    ) {
        self.id = id
        self.tool = tool
        self.selection = selection
        self.commandScope = commandScope
        self.replacementPolicy = replacementPolicy
        self.baselineProject = project
        self.previewProject = project
    }
}


/// Where a dragged clip or library item lands on the timeline.
/// Where a bin file lands and how much of it: the one request every placement
/// path shares — the bin's add button, a double-click, a drag onto a layer, a
/// drag onto the main track. A drop point and a source span are stated
/// together, so the in and out marks set in the monitor travel with the file
/// instead of being a property of the playhead.
struct EditorMediaPlacement {
    let asset: MediaAsset
    /// The output time it lands at; nil means wherever the playhead is.
    var time: TimeInterval?
    /// The row it lands on. `.mainTrack` inserts a segment and ripples.
    var lane: EditorDropLane = .newLayer
    /// The span of the source file to place; nil means the whole file. Every
    /// `add…`/`insert…` call takes it from here, so one missing file check and
    /// one clamp serve them all.
    var sourceRange: ClosedRange<TimeInterval>?
}

enum EditorDropLane: Equatable {
    case layer(Int)
    case newLayer
    case newLayerBelow
    case audio(Int)
    case newAudio
    case mainTrack
}
