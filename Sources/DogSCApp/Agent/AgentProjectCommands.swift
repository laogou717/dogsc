import AppKit
import DogSCAgentProtocol
import RecorderCore

/// Application-scoped operations for external clients. The in-editor assistant
/// remains pinned to its original document and never receives this channel.
@MainActor
final class AgentProjectCommands {
    typealias Failure = AgentBridgeServer.BridgeError
    static let shared = AgentProjectCommands(host: .live)

    struct Host {
        let index: ProjectLibraryIndex
        let destination: @MainActor () -> URL
        let scan: @Sendable ([String]) -> [LibraryProject]
        let current: @MainActor () -> AppModel?
        let canSwitch: @MainActor () -> Bool
        let connected: @MainActor (URL) -> Bool
        let activate: @MainActor (Bool) -> Void
        let open: @MainActor (URL) async throws -> Void
        var recorder: @MainActor () -> (any AgentRecordingDevice)? = { nil }
        var showRecorder: @MainActor () -> Void = {}

        @MainActor static var live: Self {
            Self(index: .shared, destination: { ProjectStore.savedProjectsFolder }, scan: LibraryProject.scan,
                 current: { WindowCoordinator.activeEditorModel },
                 canSwitch: {
                     ProjectLibraryWindow.shared.available && !AgentBridgeServer.shared.hasActiveRequests &&
                         NSApp.modalWindow == nil &&
                         !NSApp.windows.contains { $0.isVisible && $0.attachedSheet != nil }
                 }, connected: { url in
                     guard let session = WindowCoordinator.activeEditorModel?.editorSessionID else { return false }
                     let editor = AgentBridgeServer.shared
                     return editor.isPrepared(for: session) && sameProject(editor.projectPackageURL(), url)
                 }, activate: { library in
                     NSApp.activate(ignoringOtherApps: true)
                     if library { ProjectLibraryWindow.shared.show() }
                     else { WindowCoordinator.bringCurrentWindowFront() }
                 }, open: { url in
                     let model = WindowCoordinator.activeEditorModel ?? WindowCoordinator.recorderModel
                     EditorMenuBridge.shared.captureLibraryPosition()
                     NSApp.activate(ignoringOtherApps: true)
                     ProjectLibraryWindow.shared.open(url)
                     await model?.projectOpenTask?.value
                 }, recorder: { WindowCoordinator.recorderModel }, showRecorder: {
                     WindowCoordinator.presentRecorderForAssistant()
                 })
        }
    }

    private let channel = AgentBridgeServer.Channel(scope: .application)
    private let host: Host
    private let recording = AgentRecordingCommands()
    private(set) var switching = false
    private(set) var terminating = false

    init(host: Host) { self.host = host }

    func start() {
        guard AgentBridgeServer.Channel.isDogSC else { return }
        channel.start { [weak self] method, params in
            guard let self else { throw CancellationError() }
            return try await self.perform(method, params)
        }
    }

    func stop() { channel.stop() }

    /// An external create may be copying files before any editor exists.
    /// Stop accepting changes and let the draft publish or clean itself up.
    func beginTermination() { terminating = true }
    func cancelTermination() { terminating = false }

    func waitForPendingChanges() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while switching || AgentBridgeServer.shared.hasActiveRequests {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return true
    }

    static func sameProject(_ current: URL?, _ target: URL) -> Bool {
        current?.standardizedFileURL.resolvingSymlinksInPath().path == target.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func validateTarget(_ params: [String: Any], current: URL?) throws {
        guard let value = params["projectPath"] else { return }
        guard let path = value as? String, path.hasPrefix("/"),
              sameProject(current, URL(fileURLWithPath: path, isDirectory: true)) else {
            throw Failure(message: "The active project changed. Check app_status and the intended project before continuing.")
        }
    }

    private var canSwitch: Bool {
        !terminating && host.current()?.projectTransitionInProgress != true && host.canSwitch()
    }

    private func status() -> [String: Any] {
        let available = canSwitch
        var info: [String: Any] = [
            "running": true, "canSwitchProject": available, "bundleID": Bundle.main.bundleIdentifier ?? "",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "state": available ? "idle" : "busy", "editorReady": false
        ]
        // Keep the outgoing session private even when the user, rather than
        // an MCP client, initiated the switch or package rename.
        guard !terminating, let model = host.current(), !model.projectTransitionInProgress,
              model.phase == .editor, let url = model.currentSession?.packageURL else { return info }
        let empty = model.project.awaitingFirstImport
        let ready = !empty && host.connected(url)
        info["state"] = model.isImportingFirstBatch ? "importing" : empty ? "empty" : ready ? "ready" : "opening"
        info["editorReady"] = ready
        info["projectPath"] = url.standardizedFileURL.path
        info["title"] = model.project.title
        info["awaitingFirstImport"] = empty
        return info
    }

    private func requireAvailable() throws {
        guard canSwitch else {
            throw Failure(message: "DogSC is busy. Finish recording, importing, exporting or editing and dismiss any dialog first.")
        }
    }

    private func opened(_ url: URL) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(8)
        while !terminating, let model = host.current(), model.phase == .editor,
              !model.projectTransitionInProgress, Self.sameProject(model.currentSession?.packageURL, url) {
            if model.project.awaitingFirstImport || host.connected(url) || ContinuousClock.now >= deadline {
                return status()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message: "Could not confirm the requested project. Check app_status before continuing.")
    }

    private func list(_ p: [String: Any]) async throws -> [String: Any] {
        guard let search = (p["search"] ?? "") as? String,
              let limit = Self.integer(p["limit"] ?? 50), (1...200).contains(limit),
              let offset = Self.integer(p["offset"] ?? 0), offset >= 0 else {
            throw Failure(message: "Expected search text, an offset >= 0 and a limit from 1 to 200.")
        }
        let known = host.index.knownPaths, scan = host.scan
        let matches = await Task.detached {
            scan(known).filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
                .sorted { $0.modified == $1.modified ? $0.id < $1.id : $0.modified > $1.modified }
        }.value
        try Task.checkCancellation()
        let current = host.current()?.currentSession?.packageURL
        let projects = matches.dropFirst(offset).prefix(limit).map { item -> [String: Any] in
            let details = host.index.details(item.url)
            let folder = host.index.folders.first { $0.id == details.folder }
            return ["title": item.title, "path": item.url.standardizedFileURL.path,
                    "folder": folder?.name ?? "", "favorite": details.favorite,
                    "active": Self.sameProject(current, item.url)]
        }
        return ["projects": projects, "total": matches.count, "offset": offset]
    }

    private static func integer(_ value: Any) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return value as? Int
    }

    private static func firstBatch(_ raw: Any?) throws -> [URL] {
        guard let paths = raw as? [String], !paths.isEmpty,
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
            throw Failure(message: "Provide a nonempty array of absolute local video or image paths.")
        }
        return paths.map { URL(fileURLWithPath: $0) }
    }

    /// This channel has an explicit allow-list. Never delegate arbitrary
    /// requests to the editor that happens to be attached at delivery time.
    func perform(_ method: String, _ p: [String: Any]) async throws -> Any {
        try Task.checkCancellation()
        // Opening the new edit can itself be asynchronous. Status and
        // stopping the already-owned take cannot depend on the editor being idle.
        let monitoring = method == "recording.status" ||
            (method == "recording.control" && p["action"] as? String == "stop")
        if method != "app.status", !monitoring, terminating || host.current()?.projectTransitionInProgress == true {
            throw Failure(message: "DogSC is closing or changing projects. Check app_status before continuing.")
        }
        switch method {
        case "app.status":
            var info = status()
            if switching {
                info["state"] = "busy"
                info["editorReady"] = false
                info["canSwitchProject"] = false
            }
            return info
        case "recording.status", "recording.prepare", "recording.start", "recording.control":
            guard !switching || monitoring, !terminating, let device = host.recorder() else {
                throw Failure(message: "Recording is unavailable. Check app_status and show the recording bar with app_launch.")
            }
            if method == "recording.prepare" {
                switching = true
                defer { switching = false }
                return try await recording.prepare(p, on: device)
            }
            return try recording.perform(method, p, on: device)
        case "project.list": return try await list(p)
        case "app.launch":
            guard let flag = (p["showLibrary"] ?? false) as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Failure(message: "showLibrary must be a boolean.") }
            guard !switching else { throw Failure(message: "A project operation is in progress.") }
            guard let show = (p["showRecorder"] ?? false) as? NSNumber,
                  CFGetTypeID(show) == CFBooleanGetTypeID(), !(flag.boolValue && show.boolValue) else {
                throw Failure(message: "Choose either showRecorder or showLibrary with a boolean value.")
            }
            if show.boolValue {
                try requireAvailable()
                host.showRecorder()
            } else {
                if flag.boolValue { try requireAvailable() }
                host.activate(flag.boolValue)
            }
            return status()
        case "project.open", "project.create", "project.summary", "media.import", "media.list", "timeline.get": break
        default: throw Failure(message: "Unknown application command.")
        }
        guard !switching else { throw Failure(message: "A project operation is in progress. Check app_status before continuing.") }
        switching = true
        defer { switching = false }
        if method == "project.create" {
            try requireAvailable()
            guard let title = p["title"] as? String, !title.contains("\0"),
                  let aspect = (p["aspectRatio"] ?? "adaptive") as? String,
                  ["adaptive", "16:9", "9:16", "1:1", "4:3"].contains(aspect),
                  let fps = Self.integer(p["frameRate"] ?? 60), [30, 60].contains(fps),
                  let rate = OutputFrameRate(rawValue: fps) else {
                throw Failure(message: "Supply a title, a supported aspectRatio and 30 or 60 fps.")
            }
            let urls = try p["paths"].map { try Self.firstBatch($0) } ?? []
            let previous = host.current()?.editorSessionID
            let url = try await ProjectCreation.create(title: title, ratio: CanvasAspectRatio(rawValue: aspect) ?? .adaptive,
                                                       frameRate: rate, paths: urls, in: host.destination())
            // A completed package remains recoverable if the editor becomes
            // busy during a long copy. Never switch away from a newer session.
            host.index.register(url)
            do {
                try Task.checkCancellation()
                try requireAvailable()
                guard previous == host.current()?.editorSessionID else { throw CancellationError() }
                try await host.open(url)
                var result = try await opened(url)
                result["mainTrackItems"] = urls.count
                return result
            } catch {
                throw Failure(message: "Project saved at \(url.path). Could not confirm opening it. Check app_status or use project_open. Do not create it again.")
            }
        }
        if method == "project.open" {
            try requireAvailable()
            guard let path = p["path"] as? String, path.hasPrefix("/"), !path.contains("\0") else {
                throw Failure(message: "Expected an absolute project path from project_list.")
            }
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard ["dogscproject", "silkyproject"].contains(url.pathExtension.lowercased()),
                  (try? url.appendingPathComponent("project.json").resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                throw Failure(message: "No DogSC project at that path.")
            }
            if !Self.sameProject(host.current()?.currentSession?.packageURL, url) {
                let previous = host.current()?.editorSessionID
                // Validate the package before asking the live editor to flush
                // and invalidate its current persistence session.
                try await Task.detached { _ = try ProjectStore.loadProject(at: url, readOnly: true) }.value
                try Task.checkCancellation()
                try requireAvailable()
                guard previous == host.current()?.editorSessionID else {
                    throw Failure(message: "The project changed while opening. Check app_status first.")
                }
            }
            try await host.open(url)
            return try await opened(url)
        }
        guard let model = host.current(), model.phase == .editor, model.project.awaitingFirstImport,
              let url = model.currentSession?.packageURL else {
            throw Failure(message: "The editor is not connected. Check app_status and open the intended project first.")
        }
        switch method {
        case "project.summary":
            var info = status()
            info["outputDuration"] = 0
            info["markers"] = []
            info["media"] = 0
            return info
        case "media.list":
            guard (p["scope"] as? String ?? "project") == "project" else {
                throw Failure(message: "Shared media is available after the first video or image import.")
            }
            return [Any]()
        case "timeline.get":
            return ["outputDuration": 0, "segments": [], "markers": [], "awaitingFirstImport": true] as [String: Any]
        case "media.import":
            try requireAvailable()
            try Self.validateTarget(p, current: url)
            let batch = try Self.firstBatch(p["paths"])
            try await model.importFirstMedia(batch)
            guard !model.project.awaitingFirstImport else { throw Failure(message: "First import did not start.") }
            var result = try await opened(url)
            result["mainTrackItems"] = batch.count
            return result
        default: throw Failure(message: "Unknown application command.")
        }
    }
}
