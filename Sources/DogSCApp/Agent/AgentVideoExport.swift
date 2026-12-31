import Foundation
import RecorderCore

/// One editor's agent receipt. The editor owns the actual job, so reconnecting
/// an assistant or cancelling a status poll cannot interrupt a movie writer.
@MainActor
final class AgentVideoExport {
    typealias Failure = AgentBridgeServer.BridgeError
    private struct Intent: Equatable {
        let thread: String?
        let revision: String
        let name: String?
        let segments: Set<UUID>?
    }
    private struct Job {
        let id = UUID()
        let intent: Intent
        let duration: Double
        let output: URL
        var outcome: VideoExporter.Outcome?
        var deliveredVersion: EditorMediaFileVersion?
    }

    let exporter: VideoExporter
    private let directory: () -> URL
    private let asset: EditorSessionContext.ProjectAssetURLResolver
    private let sourceSize: (RecorderProject) -> CGSize?
    private var job: Job?

    init(exporter: VideoExporter, directory: @escaping () -> URL = { AppPreferences.exportDirectoryURL },
         asset: @escaping EditorSessionContext.ProjectAssetURLResolver = { _ in nil },
         sourceSize: @escaping (RecorderProject) -> CGSize? = { _ in nil }) {
        self.exporter = exporter
        self.directory = directory
        self.asset = asset
        self.sourceSize = sourceSize
    }

    func start(_ params: [String: Any], thread: String?, store: EditorStore, prepared: EditorPreparedMedia?,
               wallpaper: EditorSessionContext.WallpaperURLResolver) throws -> [String: Any] {
        guard let revision = params["revision"] as? String, !revision.isEmpty else {
            throw Failure(message: "Pass the revision from a fresh timeline_get before exporting video.")
        }
        var name: String?
        if let raw = params["name"] {
            guard let text = raw as? String else { throw Failure(message: "name must be a filename.") }
            var base = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.lowercased().hasSuffix(".mp4") { base.removeLast(4) }
            guard !base.isEmpty, !base.hasPrefix("."), base.utf8.count <= 160,
                  base.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)) == nil else {
                throw Failure(message: "Use a simple filename, without a path. DogSC chooses a free name in the configured export folder.")
            }
            name = base
        }
        var segments: Set<UUID>?
        if let raw = params["segmentIds"] {
            guard let values = raw as? [String], !values.isEmpty else {
                throw Failure(message: "Supply contiguous main-track segmentIds, or omit segmentIds for a full export.")
            }
            let ids = Set(values.compactMap(UUID.init(uuidString:)))
            guard ids.count == values.count else { throw Failure(message: "Invalid or duplicate segmentIds.") }
            segments = ids
        }
        let intent = Intent(thread: thread, revision: revision, name: name, segments: segments)
        if let job, job.intent == intent, job.outcome == nil {
            return receipt(job) // A retry attaches to this writer.
        }
        guard !exporter.isExporting else { throw Failure(message: "A different export is running. No new export was started.") }
        guard store.interaction == nil, let prepared, revision == (try AgentTimelineAccess.revision(store.project)) else {
            throw Failure(message: "The editor is busy or the project changed. Wait for media, then read timeline_get again.")
        }
        let project = store.project
        let map = prepared.plan.timelineMap
        let scope = try segments.map { try EditorExportScope.selection($0, in: map) } ?? .fullProject
        let range = try scope.validatedRange(in: map)
        let folder = directory()
        let url = try name.map { try EditorExportRequestBuilder.makeOutputURL(in: folder, baseName: $0, outputKind: .video) }
            ?? EditorExportRequestBuilder.makeDefaultOutputURL(for: project, preferredProjectName: project.title, directoryURL: folder)
        let resources = EditorExportResources(project: project, wallpaperURL: wallpaper, projectURL: asset)
        let request = try EditorExportRequestBuilder.make(editorSessionID: store.sessionID, mediaGeneration: prepared.generation,
            project: project, preparedMedia: prepared, wallpaperURL: resources.wallpaper,
            sceneWallpaperURLs: resources.scenes, stickerURLs: resources.stickers, outputURL: url, outputRange: range)
        try request.assets.validateCurrentVersions()
        let settings = project.exportSettings
        let dimensions = VideoExporter.requestedDimensions(for: project, primary: prepared.primarySourceDisplaySize,
            native: sourceSize(project) ?? prepared.primarySourceDisplaySize)
        let next = Job(intent: intent, duration: range?.duration ?? prepared.outputDuration, output: request.outputURL)
        job = next
        exporter.delivery = ExportSheetSession(activeOutputURL: next.output, activeOutputKind: .video, activeDuration: next.duration,
            activeVideoCodec: settings.resolvedVideoCodec(for: dimensions), activeDimensions: settings.outputDimensions(for: dimensions),
            activeFrameRate: settings.frameRate,
            activeQuality: settings.quality, continuedInBackground: true)
        exporter.export(request: request, replacing: false) { [weak self] result in
            guard let self, self.job?.id == next.id else { return }
            self.job?.outcome = result
            if case let .delivered(url) = result {
                self.job?.deliveredVersion = EditorMediaFileVersion(url: url)
            }
        }
        return receipt(next)
    }

    func status(_ params: [String: Any], thread: String?, cancel: Bool,
                progress: ((Int) -> Void)? = nil) async throws -> [String: Any] {
        guard let current = job, thread == current.intent.thread else {
            throw Failure(message: "No assistant export for this conversation in this editor.")
        }
        if cancel || params["exportId"] != nil {
            guard let raw = params["exportId"] as? String, UUID(uuidString: raw) == current.id else {
                throw Failure(message: "This exportId is not current. No export was changed.")
            }
        }
        var wait = 0.0
        if let raw = params["waitSeconds"] {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  (0.0...15.0).contains(n.doubleValue) else {
                throw Failure(message: "waitSeconds must be between 0 and 15.")
            }
            wait = n.doubleValue
        }
        try Task.checkCancellation()
        if cancel && current.outcome == nil { exporter.cancelExport() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(wait))
        while let latest = job, latest.id == current.id {
            try Task.checkCancellation()
            if latest.outcome != nil || ContinuousClock.now >= deadline { return receipt(latest) }
            progress?(Int((min(1, max(0, exporter.exportProgress)) * 100).rounded(.down)))
            try await Task.sleep(for: .milliseconds(200))
        }
        throw Failure(message: "The requested export is no longer current.")
    }

    func continuation(for thread: String?) -> [String: Any]? {
        guard let thread, let job, job.intent.thread == thread else { return nil }
        var result = receipt(job)
        result.removeValue(forKey: "error")
        return result
    }

    private func receipt(_ item: Job) -> [String: Any] {
        var info: [String: Any] = ["exportId": item.id.uuidString, "duration": item.duration,
                                   "revision": item.intent.revision, "selection": item.intent.segments != nil]
        switch item.outcome {
        case nil:
            info["state"] = exporter.status.stage == .cancelling ? "cancelling" : "exporting"
            info["stage"] = String(describing: exporter.status.stage)
            info["progress"] = exporter.exportProgress
        case .cancelled: info["state"] = "cancelled"
        case .failed(let reason):
            info["state"] = "failed"
            info["error"] = reason
        case .delivered(let url):
            if let version = item.deliveredVersion, (version.fileSize ?? 0) > 0,
               version == EditorMediaFileVersion(url: url), url == item.output {
                info["state"] = "completed"
                info["path"] = url.path
                info["progress"] = 1.0
            } else {
                info["state"] = "unavailable"
                info["error"] = "The exported file was removed or changed after delivery."
            }
        }
        return info
    }
}
