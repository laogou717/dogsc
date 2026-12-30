import AppKit
import Combine
import Foundation
import Observation
import RecorderCore

/// Versioned, immutable media inputs captured when one editor generation is
/// opened. Replacing a project creates a new context instead of mutating these
/// values underneath an existing player or export request.
struct EditorSessionMediaInputs: Equatable, Sendable {
    let source: EditorMediaInput?
    let camera: EditorMediaInput?
    let microphone: EditorMediaInput?
    let pointerEventsID: UUID
    let pointerEvents: [PointerEventRecord]

    init(
        sourceURL: URL?,
        cameraURL: URL?,
        microphoneURL: URL?,
        pointerEvents: [PointerEventRecord]
    ) {
        source = EditorMediaInput(sourceURL)
        camera = EditorMediaInput(cameraURL)
        microphone = EditorMediaInput(microphoneURL)
        pointerEventsID = UUID()
        self.pointerEvents = pointerEvents
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
            && lhs.camera == rhs.camera
            && lhs.microphone == rhs.microphone
            && lhs.pointerEventsID == rhs.pointerEventsID
    }
}

/// The package name is the trustworthy identity for untouched/default-title
/// projects. It is presentation-only: opening `Sample Project.dogscproject` must not
/// silently rewrite project.json merely to replace `未命名录制`.
struct EditorProjectIdentity: Equatable, Sendable {
    static let defaultProjectTitle = "未命名录制"

    let packageURL: URL?
    let packageTitle: String?

    init(packageURL: URL?) {
        self.packageURL = packageURL
        let title = packageURL?
            .deletingPathExtension()
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        packageTitle = title.flatMap { $0.isEmpty ? nil : $0 }
    }

    func displayTitle(for projectTitle: String) -> String {
        let authored = projectTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !authored.isEmpty, authored != Self.defaultProjectTitle {
            return authored
        }
        return packageTitle ?? (authored.isEmpty ? Self.defaultProjectTitle : authored)
    }

    func titleDraft(for projectTitle: String) -> String {
        displayTitle(for: projectTitle)
    }
}

/// Resolves project resources against the package that belonged to this
/// editor generation. It never consults AppModel's later current session.
struct EditorWallpaperResolver: Sendable {
    let projectSession: RecordingSession?

    func resolve(_ source: BackgroundSource) -> URL? {
        switch source {
        case let .projectImage(relativePath):
            guard let projectSession else { return nil }
            return ProjectStore.resolve(
                relativePath: relativePath,
                session: projectSession
            )
        case let .systemImage(absolutePath):
            guard FileManager.default.fileExists(atPath: absolutePath) else { return nil }
            return URL(fileURLWithPath: absolutePath)
        case let .projectVideo(relativePath):
            guard let projectSession else { return nil }
            return ProjectStore.resolve(
                relativePath: relativePath,
                session: projectSession
            )
        case let .systemVideo(absolutePath):
            guard FileManager.default.fileExists(atPath: absolutePath) else { return nil }
            return URL(fileURLWithPath: absolutePath)
        case .pattern, .dynamicFlow:
            return nil
        }
    }

    func resolve(relativePath: String) -> URL? {
        guard let projectSession else { return nil }
        return ProjectStore.resolveMediaPath(relativePath, session: projectSession)
    }
}

/// Narrow observable bridge for state and commands owned by the application
/// shell. Editor views observe this adapter, never the recording AppModel.
@MainActor @Observable
final class EditorHostActions {
    private(set) var persistenceStatus: ProjectPersistenceStatus
    private(set) var errorMessage: String?
    private(set) var errorRevision: UInt64 = 0

    private let openProjectAction: () -> Void
    /// EDT-054: copies a bin image into the project for use as a sticker.
    var importOverlayImageFileAction: (URL) -> String? = { _ in nil }
    /// EDT-054: the open project's package, for project-relative assets.
    var projectPackageURL: () -> URL? = { nil }
    private let deleteProjectAction: () -> Void
    private let chooseWallpaperAction: () async -> BackgroundSource?
    private let importOverlayImageAction: () async -> String?
    private let pasteOverlayImageAction: () -> String?
    private let setErrorAction: (String?) -> Void
    private let saveProjectAction: () -> Void
    private let revealProjectAction: () -> Void
    private let exportSourceMediaAction: () -> Void
    private let renameProjectAction: (String) -> URL?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()

    init(
        persistenceStatus: ProjectPersistenceStatus,
        errorMessage: String?,
        persistenceStatusUpdates: AnyPublisher<ProjectPersistenceStatus, Never>,
        errorMessageUpdates: AnyPublisher<String?, Never>,
        openProject: @escaping () -> Void,
        deleteProject: @escaping () -> Void,
        chooseWallpaper: @escaping () async -> BackgroundSource?,
        importOverlayImage: @escaping () async -> String? = { nil },
        pasteOverlayImage: @escaping () -> String? = { nil },
        setError: @escaping (String?) -> Void,
        saveProject: @escaping () -> Void = {},
        revealProject: @escaping () -> Void = {},
        exportSourceMedia: @escaping () -> Void = {},
        renameProject: @escaping (String) -> URL? = { _ in nil }
    ) {
        self.persistenceStatus = persistenceStatus
        self.errorMessage = errorMessage
        openProjectAction = openProject
        deleteProjectAction = deleteProject
        chooseWallpaperAction = chooseWallpaper
        importOverlayImageAction = importOverlayImage
        pasteOverlayImageAction = pasteOverlayImage
        setErrorAction = setError
        saveProjectAction = saveProject
        revealProjectAction = revealProject
        exportSourceMediaAction = exportSourceMedia
        renameProjectAction = renameProject

        persistenceStatusUpdates
            .removeDuplicates()
            .sink { [weak self] status in
                guard self?.persistenceStatus != status else { return }
                self?.persistenceStatus = status
            }
            .store(in: &subscriptions)
        errorMessageUpdates
            .sink { [weak self] message in
                guard let self else { return }
                // A repeated failure is a new notice and gets its full reading
                // time; an older card's timer must not clear the new one.
                if self.errorMessage != message { self.errorMessage = message }
                self.errorRevision &+= 1
            }
            .store(in: &subscriptions)
    }

    func openProject() {
        openProjectAction()
    }

    func deleteProject() {
        deleteProjectAction()
    }

    func chooseWallpaper() async -> BackgroundSource? {
        await chooseWallpaperAction()
    }

    func importOverlayImage() async -> String? {
        await importOverlayImageAction()
    }

    func importOverlayImage(from url: URL) -> String? {
        importOverlayImageFileAction(url)
    }


    func pasteOverlayImage() -> String? {
        pasteOverlayImageAction()
    }

    func reportError(_ message: String) {
        setErrorAction(message)
    }

    func clearError() {
        setErrorAction(nil)
    }

    func revealProjectInFinder() {
        revealProjectAction()
    }

    func exportProjectSourceMedia() {
        exportSourceMediaAction()
    }

    func renameProject(to title: String) -> URL? {
        renameProjectAction(title)
    }
}

/// One atomic editor generation. The document is intentionally the sole
/// mutable project owner; every other field is a dependency or immutable
/// identity captured at the AppModel -> editor composition boundary.
@MainActor
struct EditorSessionContext {
    typealias WallpaperURLResolver = (BackgroundSource) -> URL?
    typealias ProjectAssetURLResolver = (String) -> URL?

    let id: EditorSessionID
    let document: ProjectDocument
    let projectIdentity: EditorProjectIdentity
    private(set) var playhead: EditorPlayheadHistory.Entry?
    let media: EditorSessionMediaInputs
    let exporter: VideoExporter
    let hostActions: EditorHostActions
    let projectAssetTransfer: EditorProjectAssetTransfer

    private let mediaPreparation: EditorMediaSession.Preparation
    private let wallpaperURLResolver: WallpaperURLResolver
    private let projectAssetURLResolver: ProjectAssetURLResolver

    init(
        id: EditorSessionID,
        document: ProjectDocument,
        projectIdentity: EditorProjectIdentity = EditorProjectIdentity(packageURL: nil),
        media: EditorSessionMediaInputs,
        exporter: VideoExporter,
        hostActions: EditorHostActions,
        projectAssetTransfer: EditorProjectAssetTransfer,
        mediaPreparation: @escaping EditorMediaSession.Preparation,
        wallpaperURLResolver: @escaping WallpaperURLResolver,
        projectAssetURLResolver: @escaping ProjectAssetURLResolver
    ) {
        self.id = id
        self.document = document
        self.projectIdentity = projectIdentity
        self.media = media
        self.exporter = exporter
        self.hostActions = hostActions
        self.projectAssetTransfer = projectAssetTransfer
        self.mediaPreparation = mediaPreparation
        self.wallpaperURLResolver = wallpaperURLResolver
        self.projectAssetURLResolver = projectAssetURLResolver
    }

    private struct AdditionalSourceCacheKey: Hashable {
        let id: UUID
        let screenPath: String
        let cameraPath: String?
        let microphonePath: String?
        let pointerPath: String?
        let name: String
        let cameraContentCrop: NormalizedCrop?
    }

    private final class AdditionalSourceInputCache {
        var entries: [AdditionalSourceCacheKey: EditorRecordingSourceInput] = [:]
    }

    private let additionalSourceInputCache = AdditionalSourceInputCache()

    /// Dynamic timeline/media-manifest state comes from the shared document;
    /// file identities and pointer records remain pinned to this generation.
    func mediaRequest(for project: RecorderProject) -> EditorMediaRequest {
        var request = EditorMediaRequest(
            editorSessionID: id,
            source: media.source,
            camera: media.camera,
            microphone: media.microphone,
            sourceSequence: project.timeline.sourceSequence,
            mediaManifest: project.media,
            pointerEvents: media.pointerEvents,
            pointerEventsID: media.pointerEventsID
        )
        request.packageURL = projectIdentity.packageURL
        request.audioClips = project.timeline.programAudioClips(audio: project.audio)
        request.interactionSound = InteractionSoundPlan(project: project)
        request.speech = project.timeline.speechForDucking
        request.matchCuts = project.recordingMatchCuts
        for source in project.additionalSources {
            let cacheKey = AdditionalSourceCacheKey(
                id: source.id,
                screenPath: source.media.screen.relativePath,
                cameraPath: source.media.camera?.relativePath,
                microphonePath: source.media.microphone?.relativePath,
                pointerPath: source.media.pointerEvents?.relativePath,
                name: source.name,
                cameraContentCrop: source.cameraContentCrop
            )
            if let cached = additionalSourceInputCache.entries[cacheKey] {
                var resolved = cached
                resolved.manifest = source.media
                request.additionalSources[source.id] = resolved
            } else {
                func input(_ reference: ProjectMediaReference?) -> EditorMediaInput? {
                    guard let path = reference?.relativePath else { return nil }
                    let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : projectAssetURLResolver(path)
                    return EditorMediaInput(url)
                }
                let resolved = EditorRecordingSourceInput(
                    manifest: source.media, name: source.name,
                    screen: input(source.media.screen), camera: input(source.media.camera),
                    microphone: input(source.media.microphone), pointer: input(source.media.pointerEvents),
                    cameraContentCrop: source.cameraContentCrop)
                additionalSourceInputCache.entries[cacheKey] = resolved
                request.additionalSources[source.id] = resolved
            }
        }
        return request
    }

    func cameraTimingRequest(for project: RecorderProject) -> EditorCameraTimingRequest {
        EditorCameraTimingRequest(
            editorSessionID: id,
            sourceSequence: project.timeline.sourceSequence,
            cameraReferences: Dictionary(uniqueKeysWithValues: project.sources.compactMap { source in
                source.media.camera.map { (source.id, $0) }
            })
        )
    }

    func makeMediaSession() -> EditorMediaSession {
        EditorMediaSession(preparation: mediaPreparation)
    }

    func wallpaperURL(for source: BackgroundSource) -> URL? {
        wallpaperURLResolver(source)
    }

    func projectAssetURL(for relativePath: String) -> URL? {
        projectAssetURLResolver(relativePath)
    }
}

#if !DOGSC_HEADLESS_ONLY
/// Replaces the whole immutable context only when AppModel publishes an
/// editor-generation or atomic media-location revision. It deliberately does
/// not subscribe to AppModel.objectWillChange.
@MainActor
final class EditorSessionContextProvider: ObservableObject {
    @Published private(set) var context: EditorSessionContext

    private var subscription: AnyCancellable?

    init(model: AppModel) {
        context = EditorSessionContext(model: model)
        subscription = model.$editorSessionID
            .combineLatest(model.$editorContextRevision)
            .dropFirst()
            .removeDuplicates { $0 == $1 }
            .sink { [weak self, weak model] sessionID, _ in
                guard let self, let model else { return }
                // @Published delivers the next ID before the model getter changes.
                context = EditorSessionContext(model: model, sessionID: sessionID)
            }
    }
}

extension EditorSessionContext {
    /// The only AppModel-aware composition point. No editor view retains or
    /// observes AppModel after this immutable snapshot has been constructed.
    init(model: AppModel, sessionID: UUID? = nil) {
        let id = EditorSessionID(rawValue: sessionID ?? model.editorSessionID)
        let initialPersistenceStatus = model.persistenceStatus
        let persistenceStatusUpdates = model.objectWillChange
            .compactMap { [weak model] _ -> ProjectPersistenceStatus? in
                guard model?.editorSessionID == id.rawValue else { return nil }
                return model?.persistenceStatus
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
        let hostActions = EditorHostActions(
            persistenceStatus: initialPersistenceStatus,
            errorMessage: model.errorMessage,
            persistenceStatusUpdates: persistenceStatusUpdates,
            errorMessageUpdates: model.$errorMessage
                .filter { [weak model] _ in model?.editorSessionID == id.rawValue }
                .removeDuplicates()
                .eraseToAnyPublisher(),
            openProject: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return }
                model?.openProjectPicker()
            },
            deleteProject: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return }
                model?.requestDeleteCurrentProject()
            },
            chooseWallpaper: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return nil }
                return await model?.chooseWallpaperAsset()
            },
            importOverlayImage: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return nil }
                return await model?.chooseOverlayImageAsset()?.relativePath
            },
            pasteOverlayImage: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return nil }
                return model?.importOverlayImageFromPasteboard()?.relativePath
            },
            setError: { [weak model] message in
                guard model?.editorSessionID == id.rawValue else { return }
                model?.errorMessage = message
            },
            saveProject: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return }
                model?.flushCurrentProjectInPlace()
            },
            revealProject: { [weak model] in
                guard model?.editorSessionID == id.rawValue,
                      let packageURL = model?.currentSession?.packageURL else { return }
                NSWorkspace.shared.activateFileViewerSelecting([packageURL])
            },
            exportSourceMedia: { [weak model] in
                guard model?.editorSessionID == id.rawValue else { return }
                model?.exportCurrentProjectSourceMedia()
            },
            renameProject: { [weak model] newTitle in
                guard model?.editorSessionID == id.rawValue else { return nil }
                model?.renameCurrentProjectPackage(to: newTitle)
                return model?.currentSession?.packageURL
            }
        )
        hostActions.importOverlayImageFileAction = { [weak model] url in
            guard model?.editorSessionID == id.rawValue, let session = model?.currentSession else { return nil }
            do {
                return try ProjectStore.importOverlayImage(from: url, session: session).relativePath
            } catch {
                model?.errorMessage = appErrorDescription(error)
                return nil
            }
        }
        hostActions.projectPackageURL = { [weak model] in
            guard model?.editorSessionID == id.rawValue else { return nil }
            return model?.currentSession?.packageURL
        }
        let wallpaperResolver = model.makeEditorWallpaperResolver()
        self.init(
            id: id,
            document: model.projectDocument,
            projectIdentity: EditorProjectIdentity(
                packageURL: model.currentSession?.packageURL
            ),
            media: EditorSessionMediaInputs(
                sourceURL: model.recordingURL,
                cameraURL: model.cameraRecordingURL,
                microphoneURL: model.microphoneRecordingURL,
                pointerEvents: model.pointerEvents
            ),
            exporter: model.exporter,
            hostActions: hostActions,
            projectAssetTransfer: EditorProjectAssetTransfer(
                session: model.currentSession
            ),
            mediaPreparation: { request in
                try await TimelinePreviewCompositionLoader.prepare(request: request)
            },
            wallpaperURLResolver: wallpaperResolver.resolve,
            projectAssetURLResolver: wallpaperResolver.resolve(relativePath:)
        )
        if let package = projectIdentity.packageURL {
            playhead = model.playheadHistory.entry(for: package, createdAt: document.project.createdAt)
        }
    }
}
#endif


/// Keep the local resume position across launches without saving UI state
/// into a portable project. A replacement file at the same path starts fresh.
@MainActor
final class EditorPlayheadHistory {
    @MainActor
    final class Entry {
        fileprivate var package: URL
        fileprivate let creation: Date
        private(set) var time: TimeInterval = 0

        fileprivate init(package: URL, creation: Date) {
            self.package = package
            self.creation = creation
            time = ProjectLibraryIndex.shared.position(package, created: creation)
        }

        func remember(_ position: TimeInterval, duration: TimeInterval) {
            // A quick close while loading must not overwrite a valid position.
            guard position.isFinite, duration.isFinite, duration > 0 else { return }
            time = EditorPlaybackClockPolicy.clampedTime(position, duration: duration)
            if ProjectLibraryIndex.shared.contains(package) {
                ProjectLibraryIndex.shared.remember(time, url: package, created: creation)
            }
        }
    }

    private var recent: [Entry] = []

    func moved(from old: URL, to new: URL) {
        let source = old.standardizedFileURL
        let target = new.standardizedFileURL
        guard source.path != target.path else { return }
        recent.removeAll { $0.package.path == target.path }
        for entry in recent where entry.package.path == source.path { entry.package = target }
    }

    func entry(for package: URL, createdAt: Date) -> Entry {
        let url = package.standardizedFileURL
        let entry = recent.first { $0.package.path == url.path && $0.creation == createdAt }
            ?? Entry(package: url, creation: createdAt)
        recent.removeAll { $0.package.path == url.path }
        recent.insert(entry, at: 0)
        if recent.count > 20 { recent.removeLast() }
        return entry
    }
}
