import Foundation
import RecorderCore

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

enum EditorInteractionCommandScope: Equatable, Hashable, Sendable {
    case selection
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

enum EditorInteractionReplacementPolicy: Equatable, Sendable {
    case cancel
    case commit(actionName: String)
}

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

struct EditorMediaPlacement {
    let asset: MediaAsset
    var time: TimeInterval?
    var lane: EditorDropLane = .newLayer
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
