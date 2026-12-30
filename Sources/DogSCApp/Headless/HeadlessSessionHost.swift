import AppKit
import AVFoundation
import Combine
import Foundation
import RecorderCore
import DogSCAgentProtocol

/// Pseudo-headless execution host for automated browser-capture & MCP workflows.
///
/// Activated ONLY when one of `--headless-import`, `--headless-export`, or
/// `--headless-daemon` is passed on the command line. Normal launches without
/// these flags bypass this type completely and run the standard DogSC desktop GUI.
@MainActor
final class HeadlessSessionHost {
    private static let supportedFlags: Set<String> = [
        "--headless-import",
        "--headless-export",
        "--headless-daemon",
        "--headless-help",
    ]

    static func shouldHandle(_ arguments: [String]) -> Bool {
        arguments.dropFirst().contains { supportedFlags.contains($0) }
    }

    static func run(arguments: [String]) -> Never {
        // Never activate a Dock icon, menu bar take-over, or steal foreground focus.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        if arguments.contains("--headless-help") {
            printUsage()
            Foundation.exit(0)
        }

        let host = HeadlessSessionHost(arguments: arguments)
        host.start()
        app.run()
        Foundation.exit(0)
    }

    private let arguments: [String]
    private var persistenceCancellable: AnyCancellable?
    private var mediaSyncCancellable: AnyCancellable?
    private var sigintSource: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?

    // Retained while `--headless-daemon` is active.
    private var activeSession: RecordingSession?
    private var activeDocument: ProjectDocument?
    private var activeStore: EditorStore?
    private var activeContext: EditorSessionContext?
    private var activeMediaSession: EditorMediaSession?
    private var activePlayback: EditorPlaybackController?
    private var activeMediaPrepareTask: Task<Void, Never>?

    private init(arguments: [String]) {
        self.arguments = arguments
    }

    private func start() {
        let args = arguments
        Task { @MainActor in
            do {
                if args.contains("--headless-import") {
                    let result = try await runImport(args: args)
                    Self.printJSON(result)
                    Foundation.exit(0)
                } else if args.contains("--headless-export") {
                    let result = try await runExport(args: args)
                    Self.printJSON(result)
                    Foundation.exit(0)
                } else if args.contains("--headless-daemon") {
                    try await runDaemon(args: args)
                } else {
                    Self.printUsage()
                    Foundation.exit(2)
                }
            } catch {
                Self.printJSON(["ok": false, "error": error.localizedDescription])
                Foundation.exit(1)
            }
        }
    }

    // MARK: - CLI Parsing

    private static func value(for flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        let next = args[idx + 1]
        return next.hasPrefix("--") ? nil : next
    }

    private static func hasFlag(_ flag: String, in args: [String]) -> Bool {
        args.contains(flag)
    }

    private static func printUsage() {
        let text = """
        DogSC Pseudo-Headless Automation CLI (runs offscreen with zero focus stealing)

        Commands:
          DogSC --headless-import --video <path.mov|mp4> --out-project <path.dogscproject>
                [--pointers <pointer.jsonl>] [--audio <voice.m4a|mp3|wav>]
                [--title <name>] [--url <browser-address>]
                [--auto-zoom] [--zoom-scale <1.6>] [--zoom-duration <0.7>]
                [--frame-style browserDark|browserLight|windowDark|windowLight|none]
                [--bg auroraFluid|cyberDriftGrid|starfieldDots|obsidianGrid|engineeringWhiteGrid|midnightDots|architecturalDots|isometricMesh]
                [--cursor-style glide|smooth|medium|rapid|none]
                [--padding <80>] [--resolution 1080p|1440p|4k|source] [--fps 30|60]

          DogSC --headless-export --project <path.dogscproject> --out <output.mp4>
                [--resolution 1080p|1440p|4k|source] [--fps 30|60]
                [--quality compact|high|maximum] [--codec h264|hevc]
                [--auto-zoom] [--zoom-scale <1.6>] [--zoom-duration <0.7>]

          DogSC --headless-daemon --project <path.dogscproject>
                [--endpoint-file <path.json>]
        """
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private static func printJSON(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            return
        }
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    // MARK: - Option Mappers

    private static func parseFrameStyle(_ raw: String?) -> ScreenFrameStyle {
        switch raw?.lowercased() {
        case "none": return .none
        case "windowlight": return .windowLight
        case "windowdark": return .windowDark
        case "browserlight": return .browserLight
        case "browserdark", nil: return .browserDark
        default: return .browserDark
        }
    }

    private static func parseBackground(_ raw: String?) -> BackgroundSource {
        switch raw?.lowercased() {
        case "obsidiangrid": return .pattern(.obsidianGrid)
        case "engineeringwhitegrid", "whitegrid": return .pattern(.engineeringWhiteGrid)
        case "midnightdots": return .pattern(.midnightDots)
        case "architecturaldots": return .pattern(.architecturalDots)
        case "isometricmesh": return .pattern(.isometricMesh)
        case "cyberdriftgrid": return .dynamicFlow(.cyberDriftGrid)
        case "starfielddots": return .dynamicFlow(.starfieldDots)
        case "aurorafluid", nil: return .dynamicFlow(.auroraFluid)
        default: return .dynamicFlow(.auroraFluid)
        }
    }

    private static func parseResolution(_ raw: String?) -> CanvasResolution {
        switch raw?.lowercased() {
        case "source": return .source
        case "1440p", "2k": return .quadHD
        case "4k", "2160p": return .ultraHD
        case "1080p", nil: return .fullHD
        default: return .fullHD
        }
    }

    private static func parseFPS(_ raw: String?) -> OutputFrameRate {
        switch raw {
        case "60": return .fps60
        case "30", nil: return .fps30
        default: return .fps30
        }
    }

    private static func parseQuality(_ raw: String?) -> ExportQuality {
        switch raw?.lowercased() {
        case "compact": return .compact
        case "maximum", "max": return .maximum
        case "high", nil: return .high
        default: return .high
        }
    }

    private static func parseCodec(_ raw: String?) -> ExportVideoCodec {
        switch raw?.lowercased() {
        case "hevc", "h265": return .hevc
        default: return .h264
        }
    }

    private static func parseCursorMotion(_ raw: String?) -> CursorMotionStyle {
        switch raw?.lowercased() {
        case "smooth": return .smooth
        case "medium": return .medium
        case "rapid": return .rapid
        case "none": return .none
        case "glide", nil: return .glide
        default: return .glide
        }
    }

    private struct HeadlessError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - 1. Headless Import (--headless-import)

    private func runImport(args: [String]) async throws -> [String: Any] {
        guard let videoPath = Self.value(for: "--video", in: args) else {
            throw HeadlessError(message: "Missing required --video <path>")
        }
        guard let outProjectPath = Self.value(for: "--out-project", in: args) else {
            throw HeadlessError(message: "Missing required --out-project <path.dogscproject>")
        }

        let fm = FileManager.default
        let sourceVideoURL = URL(fileURLWithPath: videoPath).standardizedFileURL
        guard fm.fileExists(atPath: sourceVideoURL.path) else {
            throw HeadlessError(message: "Video file does not exist: \(sourceVideoURL.path)")
        }

        var packageURL = URL(fileURLWithPath: outProjectPath).standardizedFileURL
        if packageURL.pathExtension != "dogscproject" {
            packageURL = packageURL.appendingPathExtension("dogscproject")
        }
        if fm.fileExists(atPath: packageURL.path) {
            try fm.removeItem(at: packageURL)
        }

        let mediaURL = packageURL.appendingPathComponent("media", isDirectory: true)
        let eventsURL = packageURL.appendingPathComponent("events", isDirectory: true)
        let recoveryURL = packageURL.appendingPathComponent("recovery", isDirectory: true)
        try fm.createDirectory(at: mediaURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: eventsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: recoveryURL, withIntermediateDirectories: true)

        let session = RecordingSession(packageURL: packageURL)

        // Copy screen recording into package media folder using its native extension.
        let ext = sourceVideoURL.pathExtension.isEmpty ? "mov" : sourceVideoURL.pathExtension.lowercased()
        let destVideoRelPath = "media/device-0001.\(ext)"
        let destVideoURL = packageURL.appendingPathComponent(destVideoRelPath)
        try fm.copyItem(at: sourceVideoURL, to: destVideoURL)

        // Probe video track geometry and duration to check playability & audio track presence.
        let asset = AVURLAsset(url: destVideoURL)
        let durationSeconds = (try await asset.load(.duration)).seconds
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw HeadlessError(message: "Video has invalid duration: \(destVideoURL.path)")
        }
        let hasEmbeddedAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty

        // Optional voiceover/narration audio file.
        var micRef: ProjectMediaReference? = nil
        var recordsMic = false
        if let audioPath = Self.value(for: "--audio", in: args) {
            let srcAudioURL = URL(fileURLWithPath: audioPath).standardizedFileURL
            guard fm.fileExists(atPath: srcAudioURL.path) else {
                throw HeadlessError(message: "Audio file does not exist: \(srcAudioURL.path)")
            }
            let aext = srcAudioURL.pathExtension.isEmpty ? "m4a" : srcAudioURL.pathExtension.lowercased()
            let destAudioRel = "media/microphone.\(aext)"
            let destAudioURL = packageURL.appendingPathComponent(destAudioRel)
            try fm.copyItem(at: srcAudioURL, to: destAudioURL)
            micRef = ProjectMediaReference(relativePath: destAudioRel)
            recordsMic = true
        }

        // Optional pointer events JSONL (from headless Chrome/Playwright recorder).
        var pointerRef: ProjectMediaReference? = nil
        var decodedPointers: [PointerEventRecord] = []
        if let pointersPath = Self.value(for: "--pointers", in: args) {
            let srcPointersURL = URL(fileURLWithPath: pointersPath).standardizedFileURL
            guard fm.fileExists(atPath: srcPointersURL.path) else {
                throw HeadlessError(message: "Pointers file does not exist: \(srcPointersURL.path)")
            }
            decodedPointers = try ProjectStore.decodePointerEvents(at: srcPointersURL)
            try ProjectStore.savePointerEvents(decodedPointers, session: session)
            pointerRef = ProjectMediaReference(relativePath: "events/pointer.jsonl")
        }

        // Build styling and export defaults.
        let title = Self.value(for: "--title", in: args)
            ?? packageURL.deletingPathExtension().lastPathComponent
        let browserAddress = Self.value(for: "--url", in: args) ?? ""
        let frameStyle = Self.parseFrameStyle(Self.value(for: "--frame-style", in: args))
        let background = Self.parseBackground(Self.value(for: "--bg", in: args))
        let resolution = Self.parseResolution(Self.value(for: "--resolution", in: args))
        let fps = Self.parseFPS(Self.value(for: "--fps", in: args))
        let cursorMotion = Self.parseCursorMotion(Self.value(for: "--cursor-style", in: args))
        let padding = Self.value(for: "--padding", in: args).flatMap(Double.init) ?? 84.0
        let zoomScale = Self.value(for: "--zoom-scale", in: args).flatMap(Double.init) ?? 1.6
        let zoomDuration = Self.value(for: "--zoom-duration", in: args).flatMap(Double.init) ?? 0.7

        var capture = CaptureConfiguration()
        capture.source = .window
        capture.recordsSystemAudio = hasEmbeddedAudio
        capture.recordsMicrophone = recordsMic
        capture.recordsCamera = false
        capture.captureFrameRate = fps

        var canvas = CanvasStyle()
        canvas.aspectRatio = .landscape
        canvas.backgroundSource = background
        canvas.padding = padding
        canvas.cornerRadius = 20
        canvas.shadowStrength = 0.34
        canvas.screenFrame = frameStyle
        canvas.screenFrameTitle = title
        canvas.screenFrameBrowserAddress = browserAddress

        var motion = MotionStyle()
        motion.screen = .focused
        motion.cursor = cursorMotion
        motion.defaultZoomEasing = .spring
        motion.defaultZoomScale = zoomScale
        motion.defaultZoomTransitionDuration = zoomDuration

        var cursorStyle = CursorStyle()
        cursorStyle.assetID = decodedPointers.isEmpty ? .hidden : .roundedArrow
        cursorStyle.size = 1.35
        cursorStyle.clickEffectStyle = .ripple
        cursorStyle.pressesOnClick = true
        cursorStyle.hideWhenIdle = false

        var exportSettings = ExportSettings()
        exportSettings.frameRate = fps
        exportSettings.resolution = resolution
        exportSettings.videoCodec = .h264
        exportSettings.quality = .high

        var zoomClips: [ZoomAnimationClip] = []
        if Self.hasFlag("--auto-zoom", in: args), !decodedPointers.isEmpty {
            // Synthetic browser recordings have no physical "stop recording" click,
            // so pass discardLastClick: false to preserve every authored click.
            zoomClips = AutoZoomPlanner.makeAnimations(
                for: decodedPointers,
                zoomScale: zoomScale,
                easing: .spring,
                transitionDuration: zoomDuration,
                discardLastClick: false
            )
            // Clamp zoom clips strictly within the recorded duration.
            zoomClips = zoomClips.compactMap { clip in
                var c = clip
                c.startTime = max(0, min(c.startTime, max(durationSeconds - 0.1, 0)))
                c.endTime = max(c.startTime, min(c.endTime, durationSeconds))
                guard c.endTime > c.startTime + 0.05 else { return nil }
                c.enterDuration = min(c.enterDuration, c.duration)
                c.exitDuration = min(c.exitDuration, max(durationSeconds - c.endTime, 0))
                return c
            }
        }

        let manifest = ProjectMediaManifest(
            screen: ProjectMediaReference(relativePath: destVideoRelPath),
            camera: nil,
            microphone: micRef,
            pointerEvents: pointerRef
        )

        var camera = CameraStyle()
        camera.isHidden = true

        let project = RecorderProject(
            version: ProjectSchema.currentVersion,
            title: title,
            createdAt: Date(),
            capture: capture,
            canvas: canvas,
            camera: camera,
            audio: AudioStyle(),
            motion: motion,
            openingSequence: OpeningSequence(isEnabled: false),
            cursorStyle: cursorStyle,
            exportSettings: exportSettings,
            zoomAnimations: zoomClips,
            media: manifest
        )

        let staged = try ProjectStore.stageProject(project, session: session)
        try ProjectStore.commitStagedProject(at: staged, session: session)

        return [
            "ok": true,
            "project": packageURL.path,
            "duration": durationSeconds,
            "pointerEventCount": decodedPointers.count,
            "autoZoomClipCount": zoomClips.count,
            "hasAudio": hasEmbeddedAudio || recordsMic,
        ]
    }

    // MARK: - 2. Shared Project Loader for Export & Daemon

    private struct LoadedHeadlessContext {
        let snapshot: ProjectOpenSnapshot
        let document: ProjectDocument
        let store: EditorStore
        let context: EditorSessionContext
        let mediaSession: EditorMediaSession
        let playback: EditorPlaybackController
    }

    private func loadProjectForHeadless(at packageURL: URL) async throws -> LoadedHeadlessContext {
        let snapshot = try await ProjectOpenSnapshot.load(at: packageURL)
        let session = snapshot.session
        ProjectFiles.setPackage(session.packageURL)

        let document = ProjectDocument(project: snapshot.project)
        let sessionID = EditorSessionID()
        let wallpaperResolver = EditorWallpaperResolver(projectSession: session)

        let hostActions = EditorHostActions(
            persistenceStatus: .clean,
            errorMessage: nil,
            persistenceStatusUpdates: Empty<ProjectPersistenceStatus, Never>().eraseToAnyPublisher(),
            errorMessageUpdates: Empty<String?, Never>().eraseToAnyPublisher(),
            openProject: {},
            deleteProject: {},
            chooseWallpaper: { nil },
            setError: { _ in },
            saveProject: { [weak document] in
                guard let project = document?.project else { return }
                if let staged = try? ProjectStore.stageProject(project, session: session) {
                    try? ProjectStore.commitStagedProject(at: staged, session: session)
                }
            }
        )
        hostActions.importOverlayImageFileAction = { url in
            try? ProjectStore.importOverlayImage(from: url, session: session).relativePath
        }
        hostActions.projectPackageURL = { session.packageURL }

        let context = EditorSessionContext(
            id: sessionID,
            document: document,
            projectIdentity: EditorProjectIdentity(packageURL: session.packageURL),
            media: EditorSessionMediaInputs(
                sourceURL: snapshot.recordingURL,
                cameraURL: snapshot.cameraRecordingURL,
                microphoneURL: snapshot.microphoneRecordingURL,
                pointerEvents: snapshot.pointerEvents
            ),
            exporter: VideoExporter(vault: nil),
            hostActions: hostActions,
            projectAssetTransfer: EditorProjectAssetTransfer(session: session),
            mediaPreparation: { request in
                try await TimelinePreviewCompositionLoader.prepare(request: request)
            },
            wallpaperURLResolver: wallpaperResolver.resolve,
            projectAssetURLResolver: wallpaperResolver.resolve(relativePath:)
        )

        let store = EditorStore(sessionID: sessionID, document: document, selection: .canvas)
        let mediaSession = context.makeMediaSession()
        let playback = EditorPlaybackController()

        store.recordingDurations = { [mediaSession] in mediaSession.sourceDurations }
        store.outputDuration = { [mediaSession] in mediaSession.outputDuration }
        store.playheadTime = { [playback] in playback.outputTime }
        store.seekPlayhead = { [playback] time in playback.seek(to: time) }

        let mediaReq = context.mediaRequest(for: store.project)
        await mediaSession.prepare(mediaReq)
        guard let prepared = mediaSession.prepared else {
            if case let .failed(_, message) = mediaSession.state {
                throw HeadlessError(message: "Failed to prepare media: \(message)")
            }
            throw HeadlessError(message: "Media preparation did not produce a ready payload.")
        }
        let rates: [UUID: Int] = store.project.sources.reduce(into: [:]) { values, source in
            values[source.id] = source.capture.captureFrameRate.rawValue
        }
        await playback.install(
            prepared,
            audio: store.project.audio,
            primarySegmentAudioOverrides: store.project.timeline.primarySegmentAudioOverrides,
            externalClips: store.project.timeline.programAudioClips(audio: store.project.audio),
            speech: store.project.timeline.speechForDucking,
            frameRate: store.project.capture.captureFrameRate.rawValue,
            frameRatesBySource: rates,
            cameraTimingRevision: mediaSession.cameraTimingRevision,
            normalizesAudioLoudness: true
        )

        return LoadedHeadlessContext(
            snapshot: snapshot,
            document: document,
            store: store,
            context: context,
            mediaSession: mediaSession,
            playback: playback
        )
    }

    private func performHeadlessExport(
        loaded: LoadedHeadlessContext,
        outputURL: URL,
        resolutionOverride: CanvasResolution? = nil,
        fpsOverride: OutputFrameRate? = nil,
        qualityOverride: ExportQuality? = nil,
        codecOverride: ExportVideoCodec? = nil,
        applyAutoZoom: Bool = false,
        zoomScale: Double = 1.6,
        zoomDuration: Double = 0.7
    ) async throws -> [String: Any] {
        var project = loaded.store.project
        if let resolutionOverride { project.exportSettings.resolution = resolutionOverride }
        if let fpsOverride { project.exportSettings.frameRate = fpsOverride }
        if let qualityOverride { project.exportSettings.quality = qualityOverride }
        if let codecOverride { project.exportSettings.videoCodec = codecOverride }

        if applyAutoZoom, !loaded.snapshot.pointerEvents.isEmpty {
            let duration = loaded.mediaSession.outputDuration
            var clips = AutoZoomPlanner.makeAnimations(
                for: loaded.snapshot.pointerEvents,
                zoomScale: zoomScale,
                easing: project.motion.defaultZoomEasing,
                transitionDuration: zoomDuration,
                discardLastClick: false
            )
            clips = clips.compactMap { clip in
                var c = clip
                c.startTime = max(0, min(c.startTime, max(duration - 0.1, 0)))
                c.endTime = max(c.startTime, min(c.endTime, duration))
                guard c.endTime > c.startTime + 0.05 else { return nil }
                c.enterDuration = min(c.enterDuration, c.duration)
                c.exitDuration = min(c.exitDuration, max(duration - c.endTime, 0))
                return c
            }
            project.timeline.zoomClips = clips
            try loaded.store.replaceProject(with: project, actionName: "自动运镜")
        } else if project != loaded.store.project {
            try loaded.store.replaceProject(with: project, actionName: "导出配置")
        }

        // Ensure mediaSession matches the latest project timeline before export.
        let latestReq = loaded.context.mediaRequest(for: loaded.store.project)
        await loaded.mediaSession.prepare(latestReq)
        guard let prepared = loaded.mediaSession.prepared else {
            throw HeadlessError(message: "Prepared media unavailable before export.")
        }

        let resources = EditorExportResources(
            project: loaded.store.project,
            wallpaperURL: loaded.context.wallpaperURL,
            projectURL: loaded.context.projectAssetURL
        )

        let fm = FileManager.default
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let exportRequest = try EditorExportRequestBuilder.make(
            editorSessionID: loaded.context.id,
            mediaGeneration: prepared.generation,
            project: loaded.store.project,
            preparedMedia: prepared,
            wallpaperURL: resources.wallpaper,
            sceneWallpaperURLs: resources.scenes,
            stickerURLs: resources.stickers,
            outputURL: outputURL,
            outputKind: .video,
            outputRange: nil,
            normalizesAudioLoudness: true
        )

        let cursorSources = VideoExporter.cursorSources()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let reusedFrames = try await VideoExporter.performExport(
            request: exportRequest,
            cursorSources: cursorSources,
            cache: nil,
            progressHandler: nil,
            reuseHandler: nil,
            stageHandler: { _ in }
        )
        let elapsedSeconds = ProcessInfo.processInfo.systemUptime - startedAt
        let attrs = try? fm.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        return [
            "ok": true,
            "output": outputURL.path,
            "duration": loaded.mediaSession.outputDuration,
            "zoomClipCount": loaded.store.project.timeline.zoomClips.count,
            "reusedFrames": reusedFrames,
            "fileSizeBytes": fileSize,
            "elapsedSeconds": (elapsedSeconds * 100).rounded() / 100,
        ]
    }

    // MARK: - 3. Headless Export (--headless-export)

    private func runExport(args: [String]) async throws -> [String: Any] {
        guard let projectPath = Self.value(for: "--project", in: args) else {
            throw HeadlessError(message: "Missing required --project <path.dogscproject>")
        }
        guard let outPath = Self.value(for: "--out", in: args) else {
            throw HeadlessError(message: "Missing required --out <output.mp4>")
        }

        let packageURL = URL(fileURLWithPath: projectPath).standardizedFileURL
        let outputURL = URL(fileURLWithPath: outPath).standardizedFileURL
        let loaded = try await loadProjectForHeadless(at: packageURL)

        let resolutionOverride = Self.value(for: "--resolution", in: args).map { Self.parseResolution($0) }
        let fpsOverride = Self.value(for: "--fps", in: args).map { Self.parseFPS($0) }
        let qualityOverride = Self.value(for: "--quality", in: args).map { Self.parseQuality($0) }
        let codecOverride = Self.value(for: "--codec", in: args).map { Self.parseCodec($0) }
        let applyAutoZoom = Self.hasFlag("--auto-zoom", in: args)
        let zoomScale = Self.value(for: "--zoom-scale", in: args).flatMap(Double.init) ?? 1.6
        let zoomDuration = Self.value(for: "--zoom-duration", in: args).flatMap(Double.init) ?? 0.7

        let result = try await performHeadlessExport(
            loaded: loaded,
            outputURL: outputURL,
            resolutionOverride: resolutionOverride,
            fpsOverride: fpsOverride,
            qualityOverride: qualityOverride,
            codecOverride: codecOverride,
            applyAutoZoom: applyAutoZoom,
            zoomScale: zoomScale,
            zoomDuration: zoomDuration
        )

        // Persist updated project if auto-zoom or settings were adjusted.
        if let staged = try? ProjectStore.stageProject(loaded.store.project, session: loaded.snapshot.session) {
            try? ProjectStore.commitStagedProject(at: staged, session: loaded.snapshot.session)
        }

        loaded.playback.invalidate()
        loaded.mediaSession.invalidate()
        HTMLMotionRenderer.shared.close()
        return result
    }

    // MARK: - 4. Headless Daemon (--headless-daemon)

    private func runDaemon(args: [String]) async throws {
        guard let projectPath = Self.value(for: "--project", in: args) else {
            throw HeadlessError(message: "Missing required --project <path.dogscproject>")
        }
        let packageURL = URL(fileURLWithPath: projectPath).standardizedFileURL
        let loaded = try await loadProjectForHeadless(at: packageURL)

        activeSession = loaded.snapshot.session
        activeDocument = loaded.document
        activeStore = loaded.store
        activeContext = loaded.context
        activeMediaSession = loaded.mediaSession
        activePlayback = loaded.playback

        // Keep mediaSession + playback + project.json synced whenever MCP tools mutate the project.
        let session = loaded.snapshot.session
        persistenceCancellable = loaded.document.didCommit.sink { [weak loadedDocument = loaded.document] _ in
            guard let project = loadedDocument?.project else { return }
            if let staged = try? ProjectStore.stageProject(project, session: session) {
                try? ProjectStore.commitStagedProject(at: staged, session: session)
            }
        }
        mediaSyncCancellable = loaded.document.$project.dropFirst().sink { [weak self] project in
            guard let self, let ctx = self.activeContext, let ms = self.activeMediaSession, let pb = self.activePlayback else { return }
            let nextReq = ctx.mediaRequest(for: project)
            self.activeMediaPrepareTask?.cancel()
            self.activeMediaPrepareTask = Task { @MainActor in
                await ms.prepare(nextReq)
                guard !Task.isCancelled, let prepared = ms.prepared else { return }
                let rates: [UUID: Int] = project.sources.reduce(into: [:]) { values, source in
                    values[source.id] = source.capture.captureFrameRate.rawValue
                }
                await pb.install(
                    prepared,
                    audio: project.audio,
                    primarySegmentAudioOverrides: project.timeline.primarySegmentAudioOverrides,
                    externalClips: project.timeline.programAudioClips(audio: project.audio),
                    speech: project.timeline.speechForDucking,
                    frameRate: project.capture.captureFrameRate.rawValue,
                    frameRatesBySource: rates,
                    cameraTimingRevision: ms.cameraTimingRevision,
                    normalizesAudioLoudness: true
                )
            }
        }

        let bridge = AgentBridgeServer.shared
        bridge.isHeadlessMode = true
        if let endpointFile = Self.value(for: "--endpoint-file", in: args) {
            bridge.headlessEndpointOutURL = URL(fileURLWithPath: endpointFile).standardizedFileURL
        }
        bridge.snapshotWallpaperURL = loaded.context.wallpaperURL
        bridge.pointerEventsBySource = { [weak ms = loaded.mediaSession] in
            ms?.pointerEventsBySource ?? [:]
        }
        bridge.projectPackageURL = { session.packageURL }

        bridge.headlessSaveHandler = { [weak doc = loaded.document] in
            guard let project = doc?.project else {
                throw HeadlessError(message: "No active headless project.")
            }
            let staged = try ProjectStore.stageProject(project, session: session)
            try ProjectStore.commitStagedProject(at: staged, session: session)
            return session.packageURL.path
        }

        bridge.headlessAutoZoomHandler = { [weak self, weak store = loaded.store, weak ms = loaded.mediaSession] params in
            guard self != nil, let store, let ms else {
                throw HeadlessError(message: "Headless session is not active.")
            }
            let events = ms.pointerEventsBySource[RecordingSource.primaryID] ?? loaded.snapshot.pointerEvents
            guard !events.isEmpty else {
                throw HeadlessError(message: "Project has no pointer events for auto-zoom.")
            }
            let scale = (params["scale"] as? NSNumber)?.doubleValue ?? 1.6
            let transition = (params["transitionDuration"] as? NSNumber)?.doubleValue ?? 0.7
            let discardLast = params["discardLastClick"] as? Bool ?? false
            let duration = ms.outputDuration
            var clips = AutoZoomPlanner.makeAnimations(
                for: events,
                zoomScale: scale,
                easing: store.project.motion.defaultZoomEasing,
                transitionDuration: transition,
                discardLastClick: discardLast
            )
            clips = clips.compactMap { clip in
                var c = clip
                c.startTime = max(0, min(c.startTime, max(duration - 0.1, 0)))
                c.endTime = max(c.startTime, min(c.endTime, duration))
                guard c.endTime > c.startTime + 0.05 else { return nil }
                c.enterDuration = min(c.enterDuration, c.duration)
                c.exitDuration = min(c.exitDuration, max(duration - c.endTime, 0))
                return c
            }
            var updated = store.project
            updated.timeline.zoomClips = clips
            try store.replaceProject(with: updated, actionName: "AI 自动运镜")
            return [
                "ok": true,
                "zoomClipCount": clips.count,
                "clips": clips.map { [
                    "id": $0.id.uuidString,
                    "start": $0.startTime,
                    "end": $0.endTime,
                    "scale": $0.scale,
                    "focusX": $0.focus.x,
                    "focusY": $0.focus.y,
                ] as [String: Any] },
            ]
        }

        bridge.headlessExportHandler = { [weak self] params in
            guard let self else { throw HeadlessError(message: "Headless host released.") }
            guard let outPath = params["path"] as? String, !outPath.isEmpty else {
                throw HeadlessError(message: "export.video requires a non-empty 'path' string.")
            }
            let outURL = URL(fileURLWithPath: outPath).standardizedFileURL
            let res = (params["resolution"] as? String).map { Self.parseResolution($0) }
            let fps = (params["fps"] as? NSNumber).map { Self.parseFPS(String($0.intValue)) }
                ?? (params["fps"] as? String).map { Self.parseFPS($0) }
            let qual = (params["quality"] as? String).map { Self.parseQuality($0) }
            let codec = (params["codec"] as? String).map { Self.parseCodec($0) }
            return try await self.performHeadlessExport(
                loaded: loaded,
                outputURL: outURL,
                resolutionOverride: res,
                fpsOverride: fps,
                qualityOverride: qual,
                codecOverride: codec
            )
        }

        bridge.headlessShutdownHandler = { [weak self] in
            self?.shutdownDaemon()
        }

        bridge.onBridgeReady = { info in
            var payload: [String: Any] = [
                "ok": true,
                "mode": "headless-daemon",
                "project": session.packageURL.path,
                "pid": info.pid,
                "port": Int(info.port),
                "token": info.token,
                "mcpArgs": info.arguments,
            ]
            if let sessionUUID = info.session {
                payload["session"] = sessionUUID.uuidString
            }
            Self.printJSON(payload)
        }

        bridge.attach(
            store: loaded.store,
            playback: loaded.playback,
            outputDuration: { [weak ms = loaded.mediaSession] in ms?.outputDuration ?? 0 },
            recordingDurations: { [weak ms = loaded.mediaSession] in ms?.sourceDurations ?? [:] },
            canvasSize: { [weak ms = loaded.mediaSession, weak store = loaded.store] in
                guard let ms, let store else { return nil }
                let size = ms.canvasSourceSize(for: store.project)
                guard size.width > 0, size.height > 0 else { return nil }
                let crop = store.project.canvas.crop.clamped()
                let d = store.project.canvas.pixelDimensions(
                    resolution: store.project.exportSettings.resolution,
                    sourceAspectRatio: Double(size.width / size.height) * crop.width / crop.height,
                    sourcePixelSize: CanvasDimensions(width: Int(size.width), height: Int(size.height))
                )
                return CGSize(width: d.width, height: d.height)
            }
        )

        installSignalHandlers()
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in self?.shutdownDaemon() }
        intSrc.resume()
        sigintSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in self?.shutdownDaemon() }
        termSrc.resume()
        sigtermSource = termSrc
    }

    private func shutdownDaemon() {
        if let session = activeSession, let project = activeDocument?.project,
           let staged = try? ProjectStore.stageProject(project, session: session) {
            try? ProjectStore.commitStagedProject(at: staged, session: session)
        }
        if let store = activeStore {
            AgentBridgeServer.shared.detach(store: store)
        }
        activeMediaPrepareTask?.cancel()
        activePlayback?.invalidate()
        activeMediaSession?.invalidate()
        HTMLMotionRenderer.shared.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            Foundation.exit(0)
        }
    }
}
