import AppKit
import Foundation
import RecorderCore

@MainActor
final class PreparationMemoryPressure {
    static let shared = PreparationMemoryPressure()
    private(set) var active = false
    let motionCaches = NSHashTable<PreparedMotionCache>.weakObjects()
    private init() {}
}

@MainActor
final class EditorExportPreparation {
    nonisolated static let preferenceKey = "DogSC.prepareVideoWhenIdle"
    static var canUseSecondEncoder: Bool { false }
    var exporting: Bool { false }
    private let vault: PreparedVideoVault?

    init(vault: PreparedVideoVault? = .application) {
        self.vault = vault
    }

    func beginExport(package: URL?) -> PreparedVideoCache? { nil }
    func endExport(delivered: Bool, preparedCoverage: PreparedVideoCoverage?) {}
}

struct EditorMonitorViewMode: Equatable {
    var expanded = false
    var focused = false
    var hidesSides: Bool { expanded || focused }
    mutating func back() {
        if focused { focused = false }
        else { expanded = false }
    }
}

enum EditorLibraryPanel {
    enum Page: String, CaseIterable, Identifiable {
        case media = "素材"
        case titles = "标题"
        case subtitles = "字幕"
        case sound = "声音"
        case ai = "AI"
        var id: String { rawValue }
    }

    static let pageKey = "editor.libraryPanel.page"
    static func lastPage(in defaults: UserDefaults = .standard) -> Page { .media }
    static func remember(_ page: Page, in defaults: UserDefaults = .standard) {}
}

struct AgentStepGroup {
    let steps: [AgentChatModel.Step]
    var title: String { steps.first?.title ?? "" }
    var isRepeatedRead: Bool { steps.count > 1 }
    static func collect(_ steps: [AgentChatModel.Step]) -> [AgentStepGroup] {
        steps.map { AgentStepGroup(steps: [$0]) }
    }
}

enum AgentAttachmentPasteboard {
    enum Content {
        case files([URL])
        case image(NSImage)
    }
    static func read(_ pasteboard: NSPasteboard) -> Content? { nil }
}

@MainActor @Observable
final class EditorMediaSelection {
    var showsLegacyRecordingAssets = false
    var ids: Set<UUID> = []
    func targets(for id: UUID) -> Set<UUID> { ids.contains(id) ? ids : [id] }
}

@MainActor
final class EditorCropSession {
    init() {}
}

enum EditorSoundCue {
    struct BundledCue { let kind: AudioClipKind }
    static func bundledCopy(at path: String) -> BundledCue? { nil }
}

enum RecordingSourcePresentation {
    static func name(_ id: UUID, in project: RecorderProject) -> String {
        project.source(id)?.name ?? "Recording"
    }
}

@MainActor
final class EditorMediaExcerpt {
    let path: String
    init(path: String) { self.path = path }
}

@MainActor
final class EditorVoiceover {
    enum Phase { case idle, recording }
    var phase: Phase = .idle
    var isActive: Bool { false }
    func finish(keep: Bool) {}
    func reachedEnd() {}
}

@MainActor
final class MediaAudition {
    static let shared = MediaAudition()
    final class EffectAudition {
        func updateMonitor(_ player: EditorPlaybackController) {}
        func belongs(to player: EditorPlaybackController) -> Bool { false }
        func stop() {}
    }
    let effect = EffectAudition()
    func stop() {}
}

struct PreparationRequest: Sendable {
    let snapshot: EditorExportSnapshot
    let project: RecorderProject
    let resources: EditorExportResources
    let session: EditorSessionID
    let normalize: Bool

    @MainActor init(context: EditorSessionContext, project: RecorderProject, media: EditorPreparedMedia, normalize: Bool) {
        session = context.id
        self.normalize = normalize
        self.project = project
        snapshot = EditorExportSnapshot(media)
        resources = EditorExportResources(project: project, wallpaperURL: context.wallpaperURL,
                                          projectURL: context.projectAssetURL)
    }

    func make() throws -> EditorExportRequest {
        try Task.checkCancellation()
        return try EditorExportRequestBuilder.make(
            editorSessionID: session, mediaGeneration: snapshot.generation,
            project: project, snapshot: snapshot, wallpaperURL: resources.wallpaper,
            sceneWallpaperURLs: resources.scenes, stickerURLs: resources.stickers,
            outputURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4"),
            normalizesAudioLoudness: normalize
        )
    }
}

@MainActor
final class TimelineInsertedPictures {
    static let shared = TimelineInsertedPictures()
    func samples<T>(version: EditorMediaFileVersion, media: T) -> [Int64: CGImage] { [:] }
    func store<T>(_ image: NSImage, version: EditorMediaFileVersion, media: T, time: TimeInterval) {}
}

struct TimelineScalePictures {
    let size: CGSize?
    let frames: [Int64: CGImage]
    func nearest(_ key: Int64, start: TimeInterval, duration: TimeInterval, still: Bool) -> (key: Int64, value: CGImage)? { nil }
}

@MainActor
final class InsertedMediaFrameCache {
    static let shared = InsertedMediaFrameCache()
    func thumbnail<T>(media: T, path: String, time: TimeInterval) async -> NSImage? { nil }
}

enum EditorWorkspaceGeometry {
    static func aspectRatio(canvas: CanvasStyle, sourceSize: CGSize) -> CGFloat {
        let sourceSize = sourceSize.width > 0 && sourceSize.height > 0 ? sourceSize : CGSize(width: 16, height: 9)
        if let fixed = canvas.resolvedFixedAspectRatio { return CGFloat(fixed) }
        let crop = canvas.crop.clamped()
        return max(sourceSize.width / max(sourceSize.height, 1) * CGFloat(crop.width / crop.height), 0.01)
    }
}

extension EditorStore {
    var lensForNewShot: RecordingLens? {
        guard let lens = project.timeline.shotCreationLens ?? openingShotEffects,
              lens.overrides?.isEmpty == false else { return nil }
        return lens
    }

    static func storingSceneEdit(_ presented: RecorderProject, in baseline: RecorderProject,
                                 segmentID: UUID) -> RecorderProject {
        var result = presented
        let previous = baseline.timeline.recordingSegment(id: segmentID)?.sceneStyle
        let style = SegmentSceneStyle(project: presented, presetID: previous?.presetID, presetName: previous?.presetName)
        result.canvas = baseline.canvas
        result.canvas.aspectRatio = presented.canvas.aspectRatio
        result.canvas.customAspectRatio = presented.canvas.customAspectRatio
        result.camera = baseline.camera
        result.cursorStyle = baseline.cursorStyle
        result.motion = baseline.motion
        result.setSceneStyle(style, forSegmentID: segmentID)
        if let media = baseline.timeline.recordingSegment(id: segmentID)?.media,
           case var .edited(segments) = result.timeline.sourceSequence,
           let index = segments.firstIndex(where: { $0.id == segmentID }) {
            segments[index].media?.usesFrameStyle = media.usesFrameStyle
            result.timeline.sourceSequence = .edited(segments)
        }
        return result
    }
}

@MainActor
func commitTimelineEdit(_ store: EditorStore, action: String, scope: EditorInteractionCommandScope = .selection,
                        _ body: @escaping (inout ProjectTimeline) -> Void) {
    _ = store.beginContinuousInteraction(commandScope: scope)
    store.updateInteraction { project in body(&project.timeline) }
    do { _ = try store.commitInteraction(actionName: action) }
    catch {
        store.cancelInteraction()
        store.reportError?(error.localizedDescription)
    }
}

@MainActor
final class EditorAssetMonitor {
    static let shared = EditorAssetMonitor()
    func returnToProgramme() {}
}

enum EditorSlider {
    @MainActor static var clickID: UUID? { nil }
}

extension ProjectTimeline {
    var consistentShotEffects: RecordingLens? { nil }
}

extension RecorderProject {
    mutating func reconcileMediaFolders(previous: RecorderProject, fromAgent: Bool) {}
}

enum SystemWallpaperLibrary {
    static func currentBackgroundSource() -> BackgroundSource? { nil }
    static func isVideoURL(_ url: URL) -> Bool {
        ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased())
    }
    static func isImageURL(_ url: URL) -> Bool {
        ["heic", "jpg", "jpeg", "png", "webp", "tiff"].contains(url.pathExtension.lowercased())
    }
}

enum MotionElementEditor {
    struct LiveDrag: Equatable, Sendable {
        let target: MotionElementTarget
        func applying(to edits: [String: MotionElementEdit]) -> [String: MotionElementEdit] { edits }
    }
    @MainActor static var liveDrag: LiveDrag? = nil
    @MainActor static var onLiveDragChange: (() -> Void)? = nil
}

@MainActor
enum AgentProjectCommands {
    static func sameProject(_ current: URL?, _ target: URL) -> Bool {
        current?.standardizedFileURL.resolvingSymlinksInPath().path
            == target.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func validateTarget(_ params: [String: Any], current: URL?) throws {
        guard let value = params["projectPath"] else { return }
        guard let path = value as? String, path.hasPrefix("/"),
              sameProject(current, URL(fileURLWithPath: path, isDirectory: true)) else {
            throw AgentBridgeServer.BridgeError(
                message: "The active project changed. Check app_status and the intended project before importing."
            )
        }
    }
}
