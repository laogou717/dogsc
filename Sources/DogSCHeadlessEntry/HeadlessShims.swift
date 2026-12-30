import AppKit
import Foundation
import QuartzCore
import RecorderCore

/// Lightweight non-SwiftUI shims for `dogsc-headless` standalone builds
/// (where SwiftUI `@State` views are omitted so CommandLineTools Swift 6.4
/// can compile without full Xcode).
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

struct ExportSheetSession {
    var activeOutputURL: URL?
    var activeOutputKind: ExportOutputKind = .video
    var activeDuration: TimeInterval = 0
    var activeVideoCodec: ExportVideoCodec = .h264
    var activeDimensions: CanvasDimensions?
    var activeFrameRate: OutputFrameRate = .fps60
    var activeQuality: ExportQuality = .high
    var continuedInBackground = false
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

enum WindowAppearanceTransition {
    @MainActor static func apply(_ appearance: NSAppearance?, to window: NSWindow) {
        window.appearance = appearance
    }
}

enum EditorTimelineZoomPolicy {
    static func clamped(_ value: Double) -> Double {
        min(max(value.isFinite ? value : 1, 0.25), 24)
    }
}

enum CaptureDevicePreferenceKey {
    static let systemAudioEnabled = "cn.laogou.dogsc.system-audio-enabled"
    static let systemAudioScope = "cn.laogou.dogsc.system-audio-scope"
    static let microphoneEnabled = "cn.laogou.dogsc.microphone-enabled"
}

@MainActor @Observable
final class CanvasParameterFeedback {
    struct Value: Equatable {
        let owner: UUID
        let title: String
        let text: String
    }
    private(set) var value: Value?
    func display(owner: UUID, title: String, text: String?) {
        if let text { value = Value(owner: owner, title: title, text: text) }
        else if value?.owner == owner { value = nil }
    }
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

enum VoiceoverMicrophone: Hashable {
    case recorder, system, device(String)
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

enum EditorTimelineDeleteTarget: Equatable {
    case primarySegment(UUID)
    case screenMotion(UUID)
    case cameraMotion(UUID)
    case zoom(UUID)
    case screenEffect(UUID)
    case mosaic(UUID)
    case sticker(UUID)
    case animation(UUID)
    case audioClip(UUID)
    case subtitle(UUID)
    case videoClip(UUID)

    init?(selection: EditorSelection?) {
        switch selection {
        case let .primarySegment(id): self = .primarySegment(id)
        case let .screenMotion(id): self = .screenMotion(id)
        case let .cameraMotion(id): self = .cameraMotion(id)
        case let .zoom(id): self = .zoom(id)
        case let .screenEffect(id): self = .screenEffect(id)
        case let .mosaic(id): self = .mosaic(id)
        case let .sticker(id): self = .sticker(id)
        case let .animation(id): self = .animation(id)
        case let .audioClip(id): self = .audioClip(id)
        case let .subtitle(id): self = .subtitle(id)
        case let .videoClip(id): self = .videoClip(id)
        case nil, .canvas, .screen, .keyboard, .crop, .zoomTrack, .screenMotionTrack, .cursor, .camera, .audio:
            return nil
        }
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

enum EditorTimelineSelectionPresentation {
    static func primarySegmentID(from selection: EditorSelection?) -> UUID? {
        if case let .primarySegment(id) = selection { return id }
        return nil
    }
    static func primarySegmentIDs(in sequence: SourceSequence) -> [UUID] {
        switch sequence {
        case .fullRecording: return []
        case let .edited(segments): return segments.map(\.id)
        }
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

enum AudioDropPlacement {
    struct UnavailableRange: LocalizedError {
        var errorDescription: String? { appLocalized("音频选段超出了文件时长，请重新选取。") }
    }

    static func sourceSpan(_ marks: ClosedRange<Double>?, duration: Double) throws -> ClosedRange<Double> {
        guard duration.isFinite, duration > 0 else { throw UnavailableRange() }
        guard let marks else { return 0...duration }
        let start = max(0, marks.lowerBound), end = min(duration, marks.upperBound)
        guard marks.lowerBound.isFinite, marks.upperBound.isFinite, start < end else { throw UnavailableRange() }
        return start...end
    }

    static func timing(at time: Double, length: Double?, duration: Double) -> OverlayTiming {
        let start = min(max(time, 0), max(0, duration - min(0.25, length ?? 0.25)))
        return OverlayTiming(startTime: start, duration: min(length ?? duration, duration - start))
    }

    static func newLane(after lanes: [Int], locks: [TimelineTrackLock]) -> Int {
        var next = (lanes.max() ?? -1) + 1
        while locks.contains(.audio(next)) { next += 1 }
        return next
    }

    static func lane(for timing: OverlayTiming, preferred: Int?, clips: [AudioClip],
                     locks: [TimelineTrackLock]) -> Int {
        let occupied = Set(clips.compactMap { clip -> Int? in
            clip.timing.startTime < timing.endTime && timing.startTime < clip.timing.endTime ? clip.lane : nil
        })
        func free(_ n: Int) -> Bool { !occupied.contains(n) && !locks.contains(.audio(n)) }
        if let preferred, free(preferred) { return preferred }
        let lanes = clips.map(\.lane)
        return lanes.filter(free).min() ?? newLane(after: lanes, locks: locks)
    }
}

enum TimelineLane: Hashable, Sendable {
    case subtitles, screenEffects, effects, layer(Int), titles(Int), audio(Int), groupHeader, moreLayers
}

enum MotionElementTarget: Equatable, Hashable, Sendable {
    case overlay(UUID)
    case mainTrack(UUID)

    var selection: EditorSelection {
        switch self {
        case let .overlay(id): .animation(id)
        case let .mainTrack(id): .primarySegment(id)
        }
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

final class PreviewLayerRetirementRequest: @unchecked Sendable {
    weak var layer: CAMetalLayer?
    let generation: UInt64

    init(layer: CAMetalLayer, generation: UInt64) {
        self.layer = layer
        self.generation = generation
    }
}

enum LegacyMotionDefaultsUpgrade {
    static func upgraded(_ motion: MotionStyle) -> MotionStyle { motion }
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

@MainActor
final class ProjectLibraryIndex {
    static let shared = ProjectLibraryIndex()
    private init() {}

    func position(_ package: URL, created: Date) -> TimeInterval { 0 }
    func contains(_ package: URL) -> Bool { false }
    func remember(_ time: TimeInterval, url: URL, created: Date) {}
    func register(_ packageURL: URL) {}
    func forget(_ packageURL: URL) {}
    func moved(from oldURL: URL, to newURL: URL) {}
}
