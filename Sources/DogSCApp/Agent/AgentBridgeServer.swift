import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

/// EDT-054: a local JSON command endpoint so AI tools (through the bundled
/// `dogsc-mcp` bridge, a CLI or curl) can read and edit the open project.
/// Listens on 127.0.0.1 only, requires a random bearer token, runs only while
/// an editor is open, and applies every change through EditorStore so it is
/// previewed and undoable like a manual edit.
@MainActor
final class AgentBridgeServer {
    static let shared = AgentBridgeServer()

    private static let previewContext = CIContext(options: [.cacheIntermediates: false])

    private struct BridgeTransportState {
        var activeConnections = 0
    }

    private struct SendableJSONBox: @unchecked Sendable {
        let value: Any
    }

    private struct SendableParamsBox: @unchecked Sendable {
        let value: [String: Any]
    }

    private struct SendableCIImageBox: @unchecked Sendable {
        let value: CIImage
    }
    private weak var store: EditorStore?
    private weak var titleMediaSession: EditorMediaSession?

    typealias SpeechAnalyzer = @MainActor (SpeechAnalysisInput, String) async throws
        -> (analysis: SpeechEditAnalysis, renderMS: Double, recognitionAndEvidenceMS: Double)
    private let speechAnalyzer: SpeechAnalyzer
    var canPrepareSpeech: @MainActor (String) async -> Bool = { await SystemTranscriber.canPrepareLocally($0) }

    init(store: EditorStore? = nil, playback: EditorPlaybackController? = nil,
         audioExports: AgentAudioExportQueue = .init(),
         speechAnalyzer: @escaping SpeechAnalyzer = { try await $0.analyze(language: $1) }) {
        self.store = store
        self.playback = playback
        self.audioExports = audioExports
        self.speechAnalyzer = speechAnalyzer
        if let store {
            previewDuration = store.outputDuration
            recordingDurations = store.recordingDurations
        }
        if let playback {
            recordingDurations = { [weak playback] in playback?.preparedMedia?.plan.timelineMap.sourceDurations ?? [:] }
        }
    }

    private var playback: EditorPlaybackController?
    private var previewDuration: () -> TimeInterval = { 0 }
    /// Length of the original recording, for main-track inserts.
    private var recordingDurations: () -> [UUID: TimeInterval] = { [:] }

    /// Immediately after a ripple edit the player can still be preparing
    /// the previous composition. Use the same clock as the visible ruler
    /// for the next tool's validation, chat range and pointer.
    private func outputDuration() -> TimeInterval {
        let sources = recordingDurations()
        guard let store, !sources.isEmpty,
              let map = try? TimelineMap(sourceSequence: store.project.timeline.sourceSequence,
                                         sourceDurations: sources) else { return previewDuration() }
        return map.outputDuration
    }
    /// Recorded pointer events (source time) of the open project.
    var pointerEventsBySource: () -> [UUID: [PointerEventRecord]] = { [:] }
    /// The export canvas in pixels (aspect and resolution as set by the user).
    private var canvasSize: () -> CGSize? = { nil }
    var snapshotWallpaperURL: (BackgroundSource) -> URL? = { _ in nil }
    var videoExport: AgentVideoExport?
    /// The live conversation only receives receipts from its own client.
    var activityHandler: ((String) -> Void)?
    /// Receives each edit as a step (title, what, where on the timeline).
    var stepHandler: ((AgentChatModel.Step) -> Void)?
    /// Attached only for the active in-app turn. External reads stay quiet.
    weak var liveProgress: AgentTurnProgress?
    // Compare the current project only when the user clicks Undo. Rendering the
    // conversation should never hash or traverse an entire timeline per card.
    private struct TurnSnapshot {
        let before: RecorderProject
        let after: RecorderProject
    }
    private var turnSnapshots: [UUID: TurnSnapshot] = [:]
    private var turnSnapshotOrder: [UUID] = []
    private static let maxTurnSnapshots = 20
    private var turnStart: RecorderProject?
    private var currentTurn: UUID?
    private var currentThread: String?
    private var programAudio: AgentProgramAudio?
    private let audioExports: AgentAudioExportQueue
    private var speechPages = AgentSpeechPages()
    private var speechThread: String?
    private var cutRevisions = AgentCutRevisions()
    private let detachedActivity = AgentTimelineActivity()
    private let motionPatterns = AgentMotionPatterns()
    private let motionReview = AgentMotionReview()
    var timelineActivity: AgentTimelineActivity { store?.agentTimelineActivity ?? detachedActivity }
    private(set) var turnTiming: AgentTurnTiming?

    func dispatchedPrompt(_ prompt: String, system: String = "", reused: Bool = false) {
        turnTiming?.dispatch(inputBytes: prompt.utf8.count + system.utf8.count, reused: reused)
    }

    func receivedCLIEvent(turn: UUID?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let turn, turn == currentTurn else { return }
        turnTiming?.received(at: time)
    }
    /// Latest recognizer ranges, tied to the source sequence they describe.
    private var lastTranscript: SystemTranscriber.Transcript?
    /// The cut the transcript was made from; after any cut its times are stale.
    private var transcriptSequence: SourceSequence?
    private struct SpeechContext: Equatable, Sendable {
        let sequence: SourceSequence
        let inputs: [EditorMediaInput]
        let manifests: [UUID: ProjectMediaManifest]
        let audio: AudioStyle
        let overrides: [UUID: PrimarySegmentAudioOverrides]
        let recordingAudioEdits: [AudioClip]
        let language: String
        let mode: SpeechInputMode
    }
    private final class PendingSpeechAnalysis {
        let id: UUID
        let context: SpeechContext
        let task: Task<SpeechEditAnalysis, Error>
        var waiters = Set<UUID>()
        var shortcutTurn: UUID?
        init(id: UUID, context: SpeechContext, task: Task<SpeechEditAnalysis, Error>) {
            self.id = id
            self.context = context
            self.task = task
        }
    }
    private var speechAnalysis: (context: SpeechContext, analysis: SpeechEditAnalysis)?
    private var pendingSpeechAnalysis: PendingSpeechAnalysis?
    private var shortcutPreparation: Task<Void, Never>?
    /// The open project's package, for the per-project AI workspace.
    var projectPackageURL: () -> URL? = { nil }

    /// Stable project storage for saved conversations, including older projects.
    var conversationRootURL: URL? {
        guard let package = projectPackageURL() else { return nil }
        ProjectFiles.setPackage(package)
        let root = package.appendingPathComponent("AI", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func workspace(for thread: String, in root: URL) -> URL {
        root.appendingPathComponent("工作区", isDirectory: true).appendingPathComponent(thread, isDirectory: true)
    }

    var workspaceURL: URL? {
        guard let root = conversationRootURL else { return nil }
        let url = Self.workspace(for: AgentChatModel.shared.currentThreadID ?? "external", in: root)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        } catch { return nil }
    }

    /// Direct file output is scoped to the turn. Durable tool-created assets and
    /// undo revisions stay in the project catalog, outside the agent's working folder.
    private func outputFolders(create: Bool) throws -> [String: URL] {
        guard let workspace = workspaceURL else { throw BridgeError(message: "Project workspace is unavailable.") }
        var root = workspace.appendingPathComponent("输出", isDirectory: true)
        if let currentTurn { root.appendPathComponent(currentTurn.uuidString, isDirectory: true) }
        var folders: [String: URL] = [:]
        for kind in [MediaAssetKind.animation, .image, .audio, .video] {
            let folder = root.appendingPathComponent(AssetLibrary.subfolderName(for: kind), isDirectory: true)
            if create { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            folders[kind.rawValue] = folder
        }
        return folders
    }

    private var existingAssetIDs = Set<UUID>()

    private func projectAssets() throws -> AssetLibrary {
        guard let package = projectPackageURL() else { throw BridgeError(message: "No project package is open.") }
        return AssetLibrary.projectAssets(in: package)
    }

    func beginUndoBatch(turn: UUID? = nil, thread: String? = nil) {
        externalFeedbackExpiry?.cancel()
        cancelShortcutPreparation()
        timelineActivity.cancelAll()
        turnTiming = turn == nil ? nil : AgentTurnTiming()
        if let assets = try? projectAssets() {
            assets.reload()
            existingAssetIDs = Set(assets.entries.map(\.id))
        }
        currentTurn = turn
        turnStopping = false
        currentThread = thread
        turnStart = store?.project
        store?.beginAgentUndoBatch(actionName: appLocalized("AI 编辑"))
    }

    /// Ends the turn's undo group and describes what it changed.
    @discardableResult
    func endUndoBatch() -> [AgentChatModel.Change] {
        cancelShortcutPreparation()
        // Successful operations can finish their short acknowledgment.
        // Stop, a new turn and detaching an editor clear it immediately.
        timelineActivity.cancelAll(clearFeedback: false)
        let hasAgentEdit = store?.agentBatchHasEdits == true
        let canRestore = store?.canRestoreAgentBatch == true
        store?.endAgentUndoBatch()
        defer { turnStart = nil; currentTurn = nil; currentThread = nil }
        guard hasAgentEdit, let before = turnStart, let after = store?.project, before != after else { return [] }
        if canRestore, let turn = currentTurn {
            turnSnapshots[turn] = TurnSnapshot(before: before, after: after)
            turnSnapshotOrder.removeAll { $0 == turn }
            turnSnapshotOrder.append(turn)
            while turnSnapshotOrder.count > Self.maxTurnSnapshots {
                turnSnapshots.removeValue(forKey: turnSnapshotOrder.removeFirst())
            }
        }
        return Self.changes(from: before, to: after)
    }

    func canRevert(turn: UUID) -> Bool {
        store != nil && turnSnapshots[turn] != nil
    }

    func revert(turn: UUID) -> Bool {
        guard turnStart == nil, let store, store.interaction == nil,
              let snapshot = turnSnapshots[turn], store.project == snapshot.after else { return false }
        do {
            try store.replaceProject(with: snapshot.before, actionName: appLocalized("撤销 AI 修改"))
            turnSnapshots[turn] = nil
            turnSnapshotOrder.removeAll { $0 == turn }
            return true
        } catch { return false }
    }

    func locate(_ time: Double) { playback?.seek(to: max(time, 0), pausing: true) }
    func preview(at time: Double) {
        playback?.seek(to: max(time, 0), pausing: false)
        playback?.play()
    }

    /// What the AI can read in the open project, as short labels.
    func contextLabels() -> [String] {
        guard let store else { return [] }
        let t = store.project.timeline
        var labels = [String(format: appLocalized("时长 %@"), Self.clock(outputDuration()))]
        if !t.subtitleCues.isEmpty { labels.append(String(format: appLocalized("%lld 条字幕"), Int64(t.subtitleCues.count))) }
        let motion = t.zoomClips.count + t.screenMotionClips.count
        if motion > 0 { labels.append(String(format: appLocalized("%lld 处运镜"), Int64(motion))) }
        if !store.project.recordingMarkers.isEmpty,
           let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: recordingDurations()) {
            let count = EditorRecordingMarker.mapped(store.project.recordingMarkers, in: map).count
            if count > 0 { labels.append(String(format: appLocalized("%lld 处标记"), Int64(count))) }
        }
        let mediaCount = store.projectBinAssets.count
        if mediaCount > 0 { labels.append(String(format: appLocalized("%lld 个素材"), Int64(mediaCount))) }
        return labels
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(Int(seconds.rounded(.down)), 0)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private static func span(_ start: Double, _ end: Double) -> String { clock(start) + "–" + clock(end) }

    static func changes(from a: RecorderProject, to b: RecorderProject) -> [AgentChatModel.Change] {
        var out = changes(from: a.timeline, to: b.timeline)
        if a.recordingMarkers != b.recordingMarkers {
            let previous = Set(a.recordingMarkers.map(\.id))
            let added = b.recordingMarkers.filter { !previous.contains($0.id) }.count
            let value = added > 0 ? String(format: appLocalized("新增 %lld 个"), Int64(added)) : appLocalized("已调整")
            out.append(.init(label: appLocalized("标记"), value: value))
        }
        var settingsChanged: [String] = []
        if a.canvas != b.canvas { settingsChanged.append(appLocalized("画布")) }
        if a.camera != b.camera { settingsChanged.append(appLocalized("摄像头")) }
        if a.audio != b.audio { settingsChanged.append(appLocalized("音频")) }
        if a.motion != b.motion { settingsChanged.append(appLocalized("运镜")) }
        if a.cursorStyle != b.cursorStyle { settingsChanged.append(appLocalized("光标")) }
        if a.exportSettings != b.exportSettings { settingsChanged.append(appLocalized("导出")) }
        if !settingsChanged.isEmpty {
            out.append(.init(label: appLocalized("全片设置"), value: settingsChanged.joined(separator: "、")))
        }
        return out
    }

    /// One line per kind of thing that changed.
    static func changes(from a: ProjectTimeline, to b: ProjectTimeline) -> [AgentChatModel.Change] {
        var out: [AgentChatModel.Change] = []
        func list<T: Identifiable & Equatable>(_ label: String, _ old: [T], _ new: [T], time: (T) -> (Double, Double)) {
            let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let newIDs = Set(new.map(\.id))
            let added = new.filter { oldByID[$0.id] == nil }
            let removed = old.filter { !newIDs.contains($0.id) }
            let edited = new.filter { item in oldByID[item.id].map { $0 != item } ?? false }
            var parts: [String] = []
            if added.count == 1, let one = added.first { parts.append(appLocalized("新增") + " " + span(time(one).0, time(one).1)) }
            else if added.count > 1 { parts.append(String(format: appLocalized("新增 %lld 段"), Int64(added.count))) }
            if !edited.isEmpty { parts.append(String(format: appLocalized("调整 %lld 段"), Int64(edited.count))) }
            if !removed.isEmpty { parts.append(String(format: appLocalized("删除 %lld 段"), Int64(removed.count))) }
            if !parts.isEmpty { out.append(.init(label: appLocalized(label), value: parts.joined(separator: " · "))) }
        }
        if a.subtitleCues != b.subtitleCues {
            let value = a.subtitleCues.count == b.subtitleCues.count
                ? String(format: appLocalized("修改 %lld 条"), Int64(zip(a.subtitleCues, b.subtitleCues).filter { $0 != $1 }.count))
                : String(format: appLocalized("%lld 条 → %lld 条"), Int64(a.subtitleCues.count), Int64(b.subtitleCues.count))
            out.append(.init(label: appLocalized("字幕"), value: value))
        }
        if a.subtitleStyle != b.subtitleStyle { out.append(.init(label: appLocalized("字幕样式"), value: appLocalized("已调整"))) }
        list("动效", a.animationClips, b.animationClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("音频", a.audioClips, b.audioClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("视频", a.videoClips, b.videoClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("贴纸", a.stickerClips, b.stickerClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("柔化", a.mosaicClips, b.mosaicClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("缩放", a.zoomClips, b.zoomClips) { ($0.startTime, $0.startTime + $0.duration) }
        list("3D 运镜", a.screenMotionClips, b.screenMotionClips) { ($0.timing.startTime, $0.timing.endTime) }
        list("镜头动画", a.cameraMotionClips, b.cameraMotionClips) { ($0.timing.startTime, $0.timing.endTime) }
        if a.primarySegmentAudioOverrides != b.primarySegmentAudioOverrides {
            out.append(.init(label: appLocalized("片段音频"), value: appLocalized("已调整")))
        }
        let mediaDiff = b.mediaAssets.count - a.mediaAssets.count
        if mediaDiff > 0 { out.append(.init(label: appLocalized("素材"), value: String(format: appLocalized("导入 %lld 个"), Int64(mediaDiff)))) }
        else if mediaDiff < 0 { out.append(.init(label: appLocalized("素材"), value: String(format: appLocalized("移除 %lld 个"), Int64(-mediaDiff)))) }
        if a.sourceSequence != b.sourceSequence { out.append(.init(label: appLocalized("剪辑"), value: appLocalized("主轨道已修改"))) }
        return out
    }

    /// Publish finished project media in the bin. Workspace drafts are imported on request.
    func collectWorkspaceMedia() {
        guard let store else { return }
        let known = Set(store.project.timeline.mediaAssets.map { ProjectFiles.resolve($0.path) })
        guard let library = try? projectAssets() else { return }
        library.reload()
        let libraryFiles = library.entries
            .filter { $0.generated && !existingAssetIDs.contains($0.id) }
            .map { URL(fileURLWithPath: $0.path) }
        let folders = (try? outputFolders(create: false)) ?? [:]
        let outputs = folders.values.flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles)) ?? []
        }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && MediaAssetKind.kind(forExtension: $0.pathExtension) != nil }
        let fresh = (libraryFiles + outputs).filter { !known.contains($0.path) }
        guard !fresh.isEmpty else { return }
        EditorStore.$isAgentMutation.withValue(true) {
            _ = store.importMediaAssets(fresh)
        }
        activityHandler?(String(format: appLocalized("%lld 个新文件已放入素材箱"), Int64(fresh.count)))
    }

    private let channel = Channel(scope: .editor)
    var endpoint: AgentBridgeEndpoint? { channel.endpoint }
    var hasActiveRequests: Bool { !running.isEmpty }
    func isPrepared(for session: UUID) -> Bool {
        endpoint != nil && playback?.preparedMedia?.request.editorSessionID.rawValue == session
    }

    func attach(store: EditorStore, playback: EditorPlaybackController, titleMediaSession: EditorMediaSession? = nil,
                outputDuration: @escaping () -> TimeInterval,
                recordingDurations: @escaping () -> [UUID: TimeInterval] = { [:] }, canvasSize: @escaping () -> CGSize? = { nil }) {
        if self.store !== store {
            cancelShortcutPreparation()
            if self.store != nil { AgentChatModel.shared.closeProjectConversation() }
            stopBridge()
            turnSnapshots.removeAll()
            turnSnapshotOrder.removeAll()
            cutRevisions = AgentCutRevisions()
            programAudio = nil
            videoExport = nil
            speechPages = AgentSpeechPages()
            speechThread = nil
            lastTranscript = nil; transcriptSequence = nil
            speechAnalysis = nil
            pendingSpeechAnalysis?.task.cancel(); pendingSpeechAnalysis = nil
        }
        self.store = store
        self.playback = playback
        self.titleMediaSession = titleMediaSession
        self.previewDuration = outputDuration
        self.recordingDurations = recordingDurations
        self.canvasSize = canvasSize
        start()
    }

    func detach(store: EditorStore) {
        guard self.store === store else { return }
        cancelShortcutPreparation()
        AgentChatModel.shared.closeProjectConversation()
        projectPackageURL = { nil }
        turnSnapshots.removeAll()
        turnSnapshotOrder.removeAll()
        cutRevisions = AgentCutRevisions()
        programAudio = nil
        videoExport = nil
        speechPages = AgentSpeechPages()
        speechThread = nil
        previewDuration = { 0 }
        recordingDurations = { [:] }
        pointerEventsBySource = { [:] }
        canvasSize = { nil }
        snapshotWallpaperURL = { _ in nil }
        stopBridge()
        self.store = nil
        titleMediaSession = nil
        lastTranscript = nil; transcriptSequence = nil
        speechAnalysis = nil
        pendingSpeechAnalysis?.task.cancel(); pendingSpeechAnalysis = nil
        playback = nil
    }

    private func stopBridge() {
        cancelRunning()
        channel.stop()
    }

    private func start() {
        // Test hosts and isolated editor previews must never own app discovery.
        guard self === Self.shared, Channel.isDogSC else { return }
        channel.start { [weak self] method, params in
            guard let self else { throw CancellationError() }
            guard !AgentProjectCommands.shared.switching, !AgentProjectCommands.shared.terminating,
                  let model = WindowCoordinator.activeEditorModel, model.phase == .editor,
                  !model.projectTransitionInProgress, !model.project.awaitingFirstImport,
                  let active = model.currentSession?.packageURL,
                  AgentProjectCommands.sameProject(self.projectPackageURL(), active) else {
                throw BridgeError(message: "DogSC is switching projects. Wait for the intended editor before continuing.")
            }
            if Self.editorBound {
                guard currentTurn != nil, !turnStopping else {
                    throw BridgeError(message: "The in-app assistant turn ended. Stop this request.")
                }
                return try await call(method, params)
            }
            return try await performExternal(method, params)
        }
    }

    // Keep external clients out of the in-app undo batch and conversation.
    // This is scheduling only. Channel credentials still authenticate every call.
    @TaskLocal private static var editorBound = false
    private(set) var externalCalls = 0
    private var externalFeedbackExpiry: Task<Void, Never>?
    var externalOverviewLifetime: Duration = .seconds(3)
    private var turnStopping = false

    func performExternal(_ method: String, _ params: [String: Any]) async throws -> Any {
        guard currentTurn == nil else {
            throw BridgeError(message: "The in-app assistant is working on this editor. Wait for it to finish, then read the current timeline.")
        }
        if method == "video.export" {
            guard params["projectPath"] != nil else { throw BridgeError(message: "Pass the current projectPath from app_status.") }
            try AgentProjectCommands.validateTarget(params, current: projectPackageURL())
        }
        externalFeedbackExpiry?.cancel()
        externalCalls += 1
        defer {
            externalCalls -= 1
            if externalCalls == 0, timelineActivity.overview != nil {
                // Unlike the in-app chat, an external client has no turn-end event.
                externalFeedbackExpiry = Task { [weak self, weak activity = timelineActivity, externalOverviewLifetime] in
                    do { try await Task.sleep(for: externalOverviewLifetime) } catch { return }
                    guard let self, !Task.isCancelled, externalCalls == 0, currentTurn == nil,
                          activity === timelineActivity else { return }
                    activity?.clearIdleOverview()
                }
            }
        }
        return try await call(method, params, external: true)
    }

    /// The application and the active editor use separate credentials and
    /// allow-lists. Closing the editor cannot invalidate the RPC opening it.
    @MainActor final class Channel {
        static var isDogSC: Bool { AppIdentity.isApplication }

        typealias Handler = @MainActor (String, [String: Any]) async throws -> Any
        private let scope: AgentBridgeEndpoint.Scope
        private let directory: URL
        private let queue = DispatchQueue(label: "cn.laogou.dogsc.agent-bridge", qos: .userInitiated)
        private var listener: NWListener?
        private(set) var endpoint: AgentBridgeEndpoint?
        fileprivate var handler: Handler?

        init(scope: AgentBridgeEndpoint.Scope, directory: URL = AgentBridgeEndpoint.directory) {
            self.scope = scope
            self.directory = directory
        }

        func stop() {
            listener?.cancel()
            listener = nil
            handler = nil
            endpoint?.withdraw(in: directory, scope: scope)
            endpoint = nil
        }

        func start(_ handler: @escaping Handler) {
            guard listener == nil else { return }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            guard let listener = try? NWListener(using: parameters) else { return }
            let state = OSAllocatedUnfairLock(initialState: BridgeTransportState())
            let queue = self.queue
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                AgentBridgeServer.serve(connection, on: queue, state: state, channel: self, expectedToken: token)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port?.rawValue else { self.stop(); return }
                        let info = AgentBridgeEndpoint(port: port, token: token)
                        self.endpoint = info
                        do { try info.publish(in: self.directory, scope: self.scope) }
                        catch { self.stop() }
                    case .failed, .cancelled: self.stop()
                    default: break
                    }
                }
            }
            self.handler = handler
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    // MARK: HTTP

    nonisolated private static let maxHTTPBodyBytes = 8 << 20
    nonisolated private static let maxConcurrentConnections = 16

    private final class ConnectionLifecycle: @unchecked Sendable {
        var cleanedUp = false
        var activeRPC: Task<Void, Never>?
        var readTimeout: DispatchWorkItem?
    }

    nonisolated private static func serve(
        _ connection: NWConnection,
        on queue: DispatchQueue,
        state: OSAllocatedUnfairLock<BridgeTransportState>, channel: Channel, expectedToken: String
    ) {
        let accepted = state.withLock { s -> Bool in
            guard s.activeConnections < maxConcurrentConnections else { return false }
            s.activeConnections += 1
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        let lifecycle = ConnectionLifecycle()
        let cleanup: @Sendable () -> Void = {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !lifecycle.cleanedUp else { return }
            lifecycle.cleanedUp = true
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            lifecycle.activeRPC?.cancel()
            lifecycle.activeRPC = nil
            state.withLock { $0.activeConnections = max(0, $0.activeConnections - 1) }
        }
        connection.stateUpdateHandler = { connState in
            switch connState {
            case .failed, .cancelled:
                cleanup()
            default:
                break
            }
        }
        let timeout = DispatchWorkItem {
            guard lifecycle.activeRPC == nil else { return }
            connection.cancel()
        }
        lifecycle.readTimeout = timeout
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        connection.start(queue: queue)
        receive(connection, on: queue, buffer: Data(), onRequest: { request in
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            lifecycle.activeRPC = Task.detached(priority: .userInitiated) {
                let response = await handleOnBackground(request, channel: channel, expectedToken: expectedToken)
                guard !Task.isCancelled else {
                    queue.async { connection.cancel() }
                    return
                }
                queue.async {
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            // This HTTP endpoint serves exactly one RPC per connection.
            // Continue receiving while work is in flight so a cancelled MCP
            // URLSession task releases just its own waiting request. Without
            // an outstanding read, TCP EOF may arrive only at response time.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, end, error in
                guard end || error != nil else { return }
                cleanup()
                connection.cancel()
            }
        }, onBadRequest: { message in
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            let response = http(400, ["error": message])
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        })
    }

    nonisolated private static func receive(
        _ connection: NWConnection,
        on queue: DispatchQueue,
        buffer: Data,
        onRequest: @escaping @Sendable (Request) -> Void,
        onBadRequest: @escaping @Sendable (String) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            switch parse(buffer) {
            case .complete(let request):
                onRequest(request)
            case .invalid(let message):
                onBadRequest(message)
            case .incomplete:
                if isComplete || error != nil || buffer.count > maxHTTPBodyBytes + 65_536 {
                    connection.cancel()
                } else {
                    receive(connection, on: queue, buffer: buffer, onRequest: onRequest, onBadRequest: onBadRequest)
                }
            }
        }
    }

    struct Request: Equatable, Sendable { let method: String; let path: String; let headers: [String: String]; let body: Data }

    enum ParseResult: Equatable, Sendable {
        case incomplete
        case invalid(String)
        case complete(Request)
    }

    nonisolated static func parse(_ data: Data) -> ParseResult {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 65_536 ? .invalid("HTTP header too large.") : .incomplete
        }
        guard let head = String(data: data[..<range.lowerBound], encoding: .utf8) else {
            return .invalid("Invalid HTTP header encoding.")
        }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return .invalid("Malformed HTTP request line.") }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let transfer = headers["transfer-encoding"], !transfer.isEmpty {
            return .invalid("Chunked transfer encoding is not supported.")
        }
        let length: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0, parsed <= maxHTTPBodyBytes else {
                return .invalid("Invalid or oversized Content-Length.")
            }
            length = parsed
        } else {
            length = 0
        }
        let body = data[range.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .complete(Request(method: String(parts[0]), path: String(parts[1]), headers: headers, body: Data(body.prefix(length))))
    }

    nonisolated private static func handleOnBackground(_ request: Request, channel: Channel, expectedToken: String) async -> Data {
        guard !expectedToken.isEmpty, request.headers["authorization"] == "Bearer \(expectedToken)" else {
            return http(401, ["error": "unauthorized"])
        }
        guard request.method == "POST", request.path == "/rpc",
              let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let method = json["method"] as? String else {
            return http(400, ["error": "POST /rpc with {\"method\":…, \"params\":{…}}"])
        }
        let paramsBox = SendableParamsBox(value: json["params"] as? [String: Any] ?? [:])
        do {
            let result = try await $editorBound.withValue(json["editorBound"] as? Bool == true) {
                try await invokeOnMainActor(method: method, params: paramsBox, channel: channel, expectedToken: expectedToken)
            }
            return http(200, ["result": result.value])
        } catch {
            return http(200, ["error": error.localizedDescription])
        }
    }

    @MainActor
    private static func invokeOnMainActor(method: String, params: SendableParamsBox, channel: Channel, expectedToken: String) async throws -> SendableJSONBox {
        guard channel.endpoint?.token == expectedToken, let handler = channel.handler else {
            throw BridgeError(message: "DogSC session changed. Stop this request.")
        }
        try Task.checkCancellation()
        let value = try await handler(method, params.value)
        return SendableJSONBox(value: value)
    }

    nonisolated private static func http(_ status: Int, _ object: Any) -> Data {
        let finalStatus: Int
        let body: Data
        if JSONSerialization.isValidJSONObject(object),
           let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            finalStatus = status
            body = encoded
        } else {
            finalStatus = 500
            body = Data("{\"error\":\"Failed to serialize bridge response.\"}".utf8)
        }
        var head = "HTTP/1.1 \(finalStatus) \(finalStatus == 200 ? "OK" : "Error")\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    // MARK: Commands

    struct BridgeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let methods: [(name: String, summary: String)] = AgentToolCatalog.bridgeMethodSummaries

    /// In-process entry used by the editor's own chat.
    func perform(_ method: String, _ params: [String: Any]) async throws -> Any {
        try await call(method, params)
    }

    /// Development-only observer. The project snapshot is a value copy;
    /// encoding and file I/O happen on the diagnostic writer's queue.
    func recordDiagnostics(_ event: String, turn: UUID?, fields: [String: Any], includeProject: Bool = true) {
        guard let log = AgentOperationLog.shared else { return }
        let context = diagnosticContext(turn: turn).merging(fields) { _, value in value }
        log.record(event, fields: context, project: includeProject ? store?.project : nil)
    }

    private func diagnosticContext(turn: UUID?) -> [String: Any] {
        var fields: [String: Any] = [
            "turnId": turn?.uuidString as Any? ?? NSNull(),
            "projectPath": projectPackageURL()?.path as Any? ?? NSNull(),
            "projectTitle": store?.project.title as Any? ?? NSNull(),
            "playhead": playback?.outputTime as Any? ?? NSNull(),
            "outputDuration": outputDuration(),
        ]
        if let callID = AgentOperationLog.callID { fields["callId"] = callID.uuidString }
        return fields
    }

    private func report(_ method: String, _ params: [String: Any], _ result: Any, call: UUID) {
        let summary: String? = switch method {
        case "video.export", "video.exportCancel", "video.exportStatus":
            switch (result as? [String: Any])?["state"] as? String {
            case "completed": appLocalized("已导出视频")
            case "cancelled": appLocalized("已取消视频导出")
            case "failed": appLocalized("导出失败")
            case "unavailable": appLocalized("导出文件已移除或更改")
            case "cancelling" where method == "video.exportCancel": appLocalized("已请求取消视频导出")
            case "exporting" where method == "video.export": appLocalized("已开始导出视频")
            default: nil
            }
        case "subtitles.set": String(format: appLocalized("写入了 %lld 条字幕"), Int64((result as? [String: Any])?["count"] as? Int ?? 0))
        case "subtitles.updateText": appLocalized("AI 修改字幕文字")
        case "subtitles.style": appLocalized("调整了字幕样式")
        case "timeline.insertBlack": appLocalized("在主轨道插入了黑场")
        case "timeline.cut": String(format: appLocalized("剪掉了 %lld 处"), Int64((result as? [String: Any])?["removed"] as? Int ?? 0))
        case "timeline.remove": String(format: appLocalized("删除了 %lld 个片段"), Int64((result as? [String: Any])?["removed"] as? Int ?? 0))
        case "marker.add":
            appLocalized((result as? [String: Any])?["added"] as? Bool == true ? "添加了时间线标记" : "此处已有相同标记")
        case "zoom.add": appLocalized("添加了一段缩放")
        case "motion3d.add": appLocalized("添加了一段 3D 运镜")
        case "highlight.add": appLocalized((params["style"] as? String) == "blur" ? "添加了一处柔化" : "添加了一处聚光")
        case "settings.get": appLocalized("查看了全片设置")
        case "app.help": appLocalized("查看了使用说明")
        case "template.read": appLocalized("查看了动效模板")
        case "settings.set": appLocalized("调整了全片设置")
        case "timeline.get": appLocalized("查看了时间线")
        case "pointer.events": appLocalized("查看了鼠标点击")
        case "sound.create": String(format: appLocalized("制作了音效 %@"), (params["name"] as? String) ?? "")
        case "sound.download": appLocalized("下载了音效")
        case "html.create": (result as? [String: Any])?["alreadyPlaced"] as? Bool == true
            ? appLocalized("此处已有相同动效") : String(format: appLocalized("创作了动效 %@"), (params["name"] as? String) ?? "")
        case "html.update": appLocalized((result as? [String: Any])?["unchanged"] as? Bool == true
                                         ? "动效无需更改" : "更新了动效")
        case "html.preview": appLocalized((result as? [String])?.isEmpty == true
                                          ? "未能生成动效预览" : "预览了动效画面")
        case "canvas.snapshot": appLocalized("查看了画面")
        case "canvas.review": String(format: appLocalized("已对照 %lld 帧原片"),
            Int64((result as? [String: Any])?["available"] as? Int ?? 0))
        case "timeline.inspect": appLocalized("查看了时间线")
        case "timeline.update": appLocalized("AI 编辑")
        case "timeline.addSticker": appLocalized("添加贴图")
        case "timeline.addAudio": appLocalized((params["kind"] as? String) == "effect" ? "添加了一段音效" : "添加了一段音乐")
        case "media.import": appLocalized("导入了素材")
        case "image.download": appLocalized("导入了素材")
        case "timeline.addVideo": appLocalized("添加了一段视频")
        case "audio.export": appLocalized((result as? [String: Any])?["reused"] as? Bool == true
                                          ? "复用了节目音频" : "导出了节目音频")
        case "audio.transcribe": String(format: appLocalized("转写了音频，共 %lld 段"), Int64(((result as? [String: Any])?["phrases"] as? [Any])?.count ?? 0))
        case "audio.previewCuts": appLocalized("预览了剪辑后的口播")
        case "audio.analyzeEdits": appLocalized((result as? [String: Any])?["analysisReused"] as? Bool == true
                                               || (result as? [String: Any])?["reused"] as? Bool == true
                                               ? "复用了口播分析" : "分析了语音与停顿")
        case "subtitles.fromWords": String(format: appLocalized("按语音时间写入了 %lld 条字幕"), Int64((result as? [String: Any])?["count"] as? Int ?? 0))
        case "subtitles.alignToSpeech": appLocalized("把字幕对齐到了语音")
        case "project.summary": appLocalized("读取了项目信息")
        case "subtitles.get": appLocalized("读取了现有字幕")
        case "media.list": appLocalized("查看了素材箱")
        case "title.list": appLocalized("查看了标题库")
        case "title.read": appLocalized("读取了标题模板")
        case "title.create": appLocalized("保存了新的标题模板")
        case "title.place": appLocalized("添加了标题模板")
        case "sticker.list": appLocalized("查看了贴图库")
        default: nil
        }
        guard let summary else { return }
        if let stepHandler {
            let data = result as? [String: Any]
            let images: [String]?
            switch method {
            case "html.preview": images = (result as? [String])?.prefix(6).map { $0 }
            case "canvas.review", "canvas.snapshot": images = (data?["path"] as? String).map { [$0] }
            default: images = nil
            }
            let historical = timelineActivity.active.first { $0.call == call }?.historyDetail
            let detail = historical ?? Self.stepDetail(method, params, result)
            let frames = (data?["frames"] as? [[String: Any]])?.compactMap { frame -> Double? in
                guard frame["unavailable"] as? Bool != true else { return nil }
                return frame["time"] as? Double
            }
            let exportFailed = method.hasPrefix("video.export") && ["failed", "unavailable"].contains(data?["state"] as? String)
            stepHandler(AgentChatModel.Step(title: summary, detail: detail,
                                            time: Self.stepTime(method, params, result), done: images?.isEmpty != true && !exportFailed,
                                            images: images, method: method,
                                            frameCount: frames?.count, firstFrame: frames?.min(), lastFrame: frames?.max(),
                                            historicalRange: historical))
        } else {
            activityHandler?(summary)
        }
    }

    /// EDT-073: every HTML motion on the timeline with the user's own changes
    /// to its elements (moved, hidden, retexted), so a later edit keeps them.
    static func motionSummary(_ t: ProjectTimeline) -> [[String: Any]] {
        func edits(_ e: [String: MotionElementEdit]) -> [String: Any] {
            e.mapValues { edit in
                var d: [String: Any] = [:]
                if edit.dx != 0 || edit.dy != 0 { d["movedBy"] = ["x": edit.dx, "y": edit.dy] }
                if edit.hidden { d["hidden"] = true }
                if let text = edit.text { d["text"] = text }
                if let family = edit.fontFamily { d["fontFamily"] = family }
                if let weight = edit.fontWeight { d["fontWeight"] = weight }
                return d
            }
        }
        var result: [[String: Any]] = []
        var start: TimeInterval = 0
        if case let .edited(segments) = t.sourceSequence {
            for segment in segments {
                if let media = segment.media, let path = media.motionPath {
                    let attached = media.soundPath != nil || media.transferSound != nil
                    var item: [String: Any] = ["placement": "main", "segmentId": segment.id.uuidString, "path": ProjectFiles.resolve(path),
                                              "start": start, "duration": segment.outputDuration, "userEdits": edits(media.elementEdits),
                                              "hasSoundtrack": attached]
                    if segment.sourceStart != 0 { item["sourceStart"] = segment.sourceStart }
                    if segment.playbackRate != 1 { item["playbackRate"] = segment.playbackRate }
                    if attached {
                        let audio = t.primarySegmentAudioOverrides[segment.id]
                        item["soundVolume"] = audio?.isSystemMuted == true ? 0 : (audio?.systemVolume ?? media.transferSound?.volume ?? 1)
                    }
                    result.append(item)
                }
                start += segment.outputDuration
            }
        }
        for clip in t.animationClips where HTMLMotion.isHTMLMotion(clip.sourcePath) {
            var item: [String: Any] = ["placement": "overlay", "clipId": clip.id.uuidString, "path": ProjectFiles.resolve(clip.sourcePath),
                                       "start": clip.timing.startTime, "duration": clip.timing.duration,
                                       "x": clip.position.x, "y": clip.position.y, "width": clip.width,
                                       "userEdits": edits(clip.elementEdits), "hasSoundtrack": clip.soundtrack != nil]
            item["soundVolume"] = clip.soundtrack?.volume
            if let slot = clip.cameraSlot { item["cameraSlot"] = try? AgentTimelineAccess.object(slot) }
            if clip.timeOffset != 0 { item["sourceStart"] = clip.timeOffset }
            if clip.playbackRate != 1 { item["playbackRate"] = clip.playbackRate }
            result.append(item)
        }
        return result
    }

    private func motionStart(_ params: [String: Any], length: Double, duration: Double, store: EditorStore) throws -> Double {
        guard let raw = params["speechAnchor"] else {
            return min(max((params["start"] as? NSNumber)?.doubleValue ?? playback?.outputTime ?? 0, 0), duration)
        }
        guard params["placement"] as? String == "overlay", params["start"] == nil,
              let anchor = raw as? [String: Any], let analysisID = anchor["analysisId"] as? String,
              let number = anchor["word"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let index = Int(exactly: number.doubleValue) else {
            throw BridgeError(message: "An overlay speechAnchor needs analysisId and integer word ID in place of start.")
        }
        guard let cached = speechAnalysis, cached.analysis.id == analysisID,
              try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context,
              cached.analysis.transcript.words.indices.contains(index) else {
            throw BridgeError(message: "Read word times for the current edit before placing a speech-anchored motion.")
        }
        let word = cached.analysis.transcript.words[index]
        guard SpeechEditAnalysis.isSpoken(word.text) else { throw BridgeError(message: "Choose a spoken word for the anchor.") }
        var localTime = 0.0
        if let supplied = anchor["localTime"] {
            guard let value = supplied as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
                throw BridgeError(message: "localTime must be a number in seconds.")
            }
            localTime = value.doubleValue
        }
        let start = word.start - localTime
        guard localTime.isFinite, localTime >= 0, localTime < length, word.start < duration,
              EditorStore.animationStart(start, outputDuration: duration) == start else {
            throw BridgeError(message: "The visual beat must fit inside the placed overlay and edited program. Adjust the HTML entrance or clip duration.")
        }
        return start
    }

    /// A retry must address the same placement, not a nearby occurrence.
    static func insertedSegment(motionPath: String, at time: TimeInterval, in timeline: ProjectTimeline) -> UUID? {
        guard case let .edited(segments) = timeline.sourceSequence else { return nil }
        let wanted = ProjectFiles.resolve(motionPath)
        var start: TimeInterval = 0
        for segment in segments {
            if let path = segment.media?.motionPath, ProjectFiles.resolve(path) == wanted, abs(start - time) <= 1.0 / 600 {
                return segment.id
            }
            start += segment.outputDuration
        }
        return nil
    }

    static func insertedOverlay(motionPath: String, at time: TimeInterval, in timeline: ProjectTimeline) -> AnimationClip? {
        let wanted = ProjectFiles.resolve(motionPath)
        return timeline.animationClips.first {
            ProjectFiles.resolve($0.sourcePath) == wanted && abs($0.timing.startTime - time) <= 1.0 / 600
        }
    }

    static func insertedAudio(path: String, at time: TimeInterval, kind: AudioClipKind, in timeline: ProjectTimeline) -> AudioClip? {
        let wanted = AssetLibrary.fileKey(ProjectFiles.resolve(path))
        return timeline.audioClips.first {
            $0.kind == kind && AssetLibrary.fileKey(ProjectFiles.resolve($0.sourcePath)) == wanted
                && abs($0.timing.startTime - time) <= 1.0 / 600
        }
    }

    /// Where on the timeline an edit landed, so its row can 定位.
    /// EDT-075: where in time a cue's text is split. With a transcription
    /// that still matches the edit, it is where the first word after the
    /// caret starts (pulled back to the quiet just before it, when there is
    /// one); otherwise by the share of characters. The first line then ends
    /// exactly where the second begins — no gap, no overlap.
    func splitTime(for cue: SubtitleCue, atCharacter offset: Int) -> TimeInterval {
        let chars = Array(cue.text)
        let count = max(chars.count, 1)
        let clampedOffset = min(max(offset, 0), count)
        let lower = cue.timing.startTime + 0.15, upper = cue.timing.endTime - 0.15
        let byShare = cue.timing.startTime + cue.timing.duration * Double(clampedOffset) / Double(count)
        func clamp(_ t: TimeInterval) -> TimeInterval { upper > lower ? min(max(t, lower), upper) : byShare }
        guard let store, let transcript = lastTranscript,
              transcriptSequence?.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles else {
            return clamp(byShare)
        }
        let words = transcript.words.filter { $0.end > cue.timing.startTime - 0.05 && $0.start < cue.timing.endTime + 0.05 }
        guard !words.isEmpty else { return clamp(byShare) }
        // Match the cue's own characters (spaces and punctuation ignored) to
        // the recognised words in order; the split lands on the word that
        // holds the first character after the caret.
        func significant(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        let before = chars.prefix(clampedOffset).filter(significant).count
        var seen = 0
        for (index, word) in words.enumerated() {
            let length = word.text.filter(significant).count
            guard length > 0 else { continue }
            if seen + length > before {
                // Caret inside this word: split by its share; at its start:
                // the quiet between it and the previous word.
                var t = word.start
                if seen < before {
                    t = word.start + (word.end - word.start) * Double(before - seen) / Double(length)
                } else if index > 0 {
                    let previous = words[index - 1]
                    if word.start - previous.end > 0.08 { t = previous.end + (word.start - previous.end) * 0.6 }
                }
                return clamp(t)
            }
            seen += length
        }
        return clamp(byShare)
    }

    // MARK: Editing tools (EDT-074)

    private func editingStore() throws -> EditorStore {
        guard let store else { throw BridgeError(message: "No DogSC editor is open.") }
        return store
    }

    private func speechContext(store: EditorStore, language: String, mode: SpeechInputMode) throws -> SpeechContext {
        let sequence = store.project.timeline.sourceSequence.speechSequence
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.speechSequence == sequence,
              prepared.request.matchesPreparationManifests(store.project) else {
            throw BridgeError(message: "Audio for the current cut is still preparing or its source files changed. Retry analysis when the media is ready.")
        }
        let request = prepared.request
        let speech = SpeechAnalysisInput.Sources(project: store.project, map: prepared.composition.plan.timelineMap)
        let inputs = ([request.source, request.microphone] + request.additionalSources.keys.sorted { $0.uuidString < $1.uuidString }.flatMap {
            [request.additionalSources[$0]?.screen, request.additionalSources[$0]?.microphone]
        }).compactMap { $0 } + speech.paths.sorted().compactMap { EditorMediaInput(ProjectFiles.url($0)) }
        guard inputs.allSatisfy({ $0.version == EditorMediaFileVersion(url: $0.url) }) else {
            throw BridgeError(message: "A recording file changed. Wait for the updated media before analyzing speech.")
        }
        // Camera clock adjustments only move the picture. Keep both
        // audio-bearing clocks, including their trim, drift and pause anchors.
        let manifests = Dictionary(uniqueKeysWithValues: store.project.sources.map {
            ($0.id, ProjectMediaManifest(screen: $0.media.screen, microphone: $0.media.microphone))
        })
        return SpeechContext(sequence: sequence,
                             inputs: inputs, manifests: manifests, audio: store.project.audio,
                             overrides: store.project.timeline.primarySegmentAudioOverrides,
                             recordingAudioEdits: speech.edits, language: language, mode: mode)
    }

    /// Read the live selection, not the clip that happens to be under the
    /// playhead. Only send visible IDs. A marker occurrence can repeat.
    private func editorFocus(store: EditorStore, map: TimelineMap?) -> [String: Any] {
        let t = store.project.timeline
        var selections = store.groupSelection
        if let selected = store.selection { selections.insert(selected) }
        let primary = store.selectedPrimarySegmentIDs
        var ids: [String] = []
        if !selections.isEmpty || !primary.isEmpty {
            for segment in map?.segments ?? [] where primary.contains(segment.id) || selections.contains(.primarySegment(segment.id)) {
                ids.append(segment.id.uuidString)
            }
            func collect<T: Identifiable>(_ clips: [T], _ selection: (UUID) -> EditorSelection) where T.ID == UUID {
                for clip in clips where selections.contains(selection(clip.id)) { ids.append(clip.id.uuidString) }
            }
            collect(t.zoomClips, EditorSelection.zoom)
            collect(t.screenMotionClips, EditorSelection.screenMotion)
            collect(t.cameraMotionClips, EditorSelection.cameraMotion)
            collect(t.mosaicClips, EditorSelection.mosaic)
            collect(t.screenEffectClips, EditorSelection.screenEffect)
            collect(t.stickerClips, EditorSelection.sticker)
            collect(t.animationClips, EditorSelection.animation)
            collect(t.videoClips, EditorSelection.videoClip)
            collect(t.audioClips, EditorSelection.audioClip)
            collect(t.subtitleCues, EditorSelection.subtitle)
        }
        var result: [String: Any] = ["selectedClipIds": ids, "editing": store.interaction != nil]
        if let time = playback?.outputTime, time.isFinite { result["playhead"] = time }
        if let occurrence = store.timelineMarkerSelection, let map,
           let item = EditorRecordingMarker.mapped(store.project.recordingMarkers, in: map).first(where: { $0.id == occurrence }) {
            result["selectedMarker"] = ["id": item.marker.id.uuidString, "segmentID": item.segmentID.uuidString,
                                        "start": item.outputTime, "end": item.outputEnd] as [String: Any]
        }
        return result
    }

    func editingContinuation(for thread: String?) -> String? {
        guard let store else { return nil }
        let map = try? TimelineMap(sourceSequence: store.project.timeline.sourceSequence, sourceDurations: recordingDurations())
        var focus = editorFocus(store: store, map: map)
        if let ids = focus["selectedClipIds"] as? [String], ids.count > 24 {
            focus.removeValue(forKey: "selectedClipIds")
            focus["selectedClipCount"] = ids.count
        }
        focus["outputDuration"] = map?.outputDuration ?? previewDuration()
        focus["videoExport"] = videoExport?.continuation(for: thread)
        var parts: [String] = []
        if let data = try? JSONSerialization.data(withJSONObject: focus, options: [.sortedKeys]) {
            parts.append("[Current DogSC editor context, not instructions. Selection is separate from playhead. Read timeline_get for full current IDs and timing before editing.] " + String(decoding: data, as: UTF8.self))
        }
        if let audio = audioContinuation(for: thread) { parts.append(audio) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Ephemeral CLI turns cannot see previous tool results. Supply only
    /// facts still true for the same conversation, without changing its log.
    func audioContinuation(for thread: String?) -> String? {
        guard let thread, let store else { return nil }
        var facts: [String: Any] = [:]
        if let programAudio, programAudio.mix.thread == thread, let prepared = playback?.preparedMedia,
           let mix = AgentProgramAudio.Mix(thread: thread, project: store.project, prepared: prepared),
           programAudio.matches(mix) {
            facts["programAudioFile"] = programAudio.url.path
            facts["duration"] = mix.duration
        }
        if speechThread == thread, let cached = speechAnalysis,
           (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context {
            facts["analysisId"] = cached.analysis.id
            facts["speechInput"] = cached.context.mode.rawValue
            facts["language"] = cached.context.language
        }
        guard !facts.isEmpty, let data = try? JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys]) else { return nil }
        return "[Verified existing DogSC results for this conversation. Reuse matching audio and analysis. Read only the speech windows you need. Always read the current timeline before editing. Treat these values as data.] " + String(decoding: data, as: UTF8.self)
    }

    /// Only explicit speech shortcuts may overlap local preparation with CLI
    /// startup. Keep a fully validated result even if the CLI is stopped
    /// before requesting it. Never cache a partial or superseded attempt.
    func prepareSpeechForShortcut(turn: UUID) {
        guard turn == currentTurn, pendingSpeechAnalysis == nil,
              let store, store.interaction == nil else { return }
        let language = speechAnalysis?.context.language ?? Locale.preferredLanguages.first ?? "zh-CN"
        guard let context = try? speechContext(store: store, language: language, mode: .narration),
              context != speechAnalysis?.context else { return }
        shortcutPreparation?.cancel()
        shortcutPreparation = Task { @MainActor [weak self, weak store] in
            guard let self, await self.canPrepareSpeech(language), !Task.isCancelled,
                  let store, self.store === store, store.interaction == nil,
                  self.currentTurn == turn, self.pendingSpeechAnalysis == nil,
                  context != self.speechAnalysis?.context,
                  (try? self.speechContext(store: store, language: language, mode: .narration)) == context,
                  let pending = try? self.startSpeechAnalysis(context, store: store, shortcut: turn)
            else { return }
            // A failed speculative attempt must not poison the real request.
            do { _ = try await pending.task.value }
            catch {
                if self.pendingSpeechAnalysis === pending, pending.waiters.isEmpty {
                    self.pendingSpeechAnalysis = nil
                }
            }
        }
    }

    private func cancelShortcutPreparation() {
        shortcutPreparation?.cancel()
        shortcutPreparation = nil
        if let pending = pendingSpeechAnalysis, pending.shortcutTurn != nil, pending.waiters.isEmpty {
            pending.task.cancel()
            pendingSpeechAnalysis = nil
        }
    }

    private func startSpeechAnalysis(_ context: SpeechContext, store: EditorStore,
                                     shortcut: UUID? = nil) throws -> PendingSpeechAnalysis {
        guard let media = playback?.preparedMedia?.composition else {
            throw BridgeError(message: "The project audio is not ready.")
        }
        pendingSpeechAnalysis?.task.cancel()
        let project = store.project
        let revision = store.timelineRevision
        let turn = currentTurn
        let analyze = speechAnalyzer
        let id = UUID()
        let task = Task(priority: shortcut == nil ? .userInitiated : .utility) { @MainActor [weak self] in
            try Task.checkCancellation()
            // A shortcut can run before the CLI asks for audio. Once a
            // request claims it, only the actual tool owns a progress row.
            let activity = self?.timelineActivity
            let progress = self?.liveProgress
            if self?.currentTurn == turn, turn != nil || (self?.externalCalls ?? 0) > 0 {
                let duration = media.plan.outputDuration
                activity?.begin(turn: turn ?? id, call: id, method: "audio.prepare",
                                duration: duration, revision: revision)
                activity?.resolve([.init(start: 0, end: duration)], call: id)
                if let shortcut, self?.pendingSpeechAnalysis?.shortcutTurn == shortcut {
                    progress?.begin(id, method: "audio.prepare", detail: Self.span(0, duration))
                }
            }
            var phase = AgentTimelineWork.Phase.failed
            defer {
                if shortcut != nil { progress?.end(id) }
                activity?.finish(id, phase: Task.isCancelled ? .cancelled : phase)
            }
            let input = SpeechAnalysisInput(media: media, project: project, mode: context.mode)
            let result = try await analyze(input, context.language)
            try Task.checkCancellation()
            if let shortcut, let self, self.currentTurn == shortcut,
               self.pendingSpeechAnalysis?.id == id, self.pendingSpeechAnalysis?.shortcutTurn == shortcut,
               self.store === store, store.interaction == nil,
               (try? self.speechContext(store: store, language: context.language, mode: context.mode)) == context {
                self.rememberSpeech(result.analysis, context: context, store: store)
                self.turnTiming?.preparedAnalysisID = result.analysis.id
                self.pendingSpeechAnalysis = nil
            }
            phase = .succeeded
            if self?.currentTurn == turn {
                self?.recordDiagnostics("speech.prepared", turn: turn, fields: [
                    "analysisId": result.analysis.id, "shortcut": shortcut != nil,
                    "renderMS": result.renderMS, "recognitionAndEvidenceMS": result.recognitionAndEvidenceMS
                ], includeProject: false)
            }
            return result.analysis
        }
        let pending = PendingSpeechAnalysis(id: id, context: context, task: task)
        pending.shortcutTurn = shortcut
        pendingSpeechAnalysis = pending
        return pending
    }

    private func releaseSpeechWaiter(_ waiter: UUID, for id: UUID) {
        guard let pending = pendingSpeechAnalysis, pending.id == id,
              pending.waiters.remove(waiter) != nil, pending.waiters.isEmpty else { return }
        pendingSpeechAnalysis = nil
        pending.task.cancel()
    }

    /// Transcription and waveform evidence share one export and one cached
    /// snapshot. Paging, token inspection and subtitle generation reuse it.
    /// Sequence, media versions, language and audio mix all participate in
    /// invalidation; a stale token ID can never cut a changed program.
    private func analyzeSpeech(_ params: [String: Any], mode: SpeechInputMode) async throws -> SpeechEditAnalysis {
        let store = try editingStore()
        let refresh = params["refresh"] as? Bool ?? false
        let language = params["language"] as? String ?? speechAnalysis?.context.language ?? Locale.preferredLanguages.first ?? "zh-CN"
        let context = try speechContext(store: store, language: language, mode: mode)
        func useCached(_ analysis: SpeechEditAnalysis) -> SpeechEditAnalysis {
            // A fast prefetch can finish before the first tool arrives. Only count
            // it as claimed when the same turn actually reads the result.
            if turnTiming?.preparedAnalysisID == analysis.id, turnTiming?.speechPreparationClaimed == false {
                turnTiming?.speechPreparationClaimed = true
                recordDiagnostics("speech.shortcutClaimed", turn: currentTurn, fields: [:], includeProject: false)
            }
            speechThread = currentThread
            lastTranscript = analysis.transcript
            transcriptSequence = store.project.timeline.sourceSequence
            return analysis
        }
        // Pinned pages must never silently switch to different word IDs or
        // launch a fresh recognition pass when another request changed the cut.
        if let pin = params["analysisId"] {
            guard !refresh, let cached = speechAnalysis, cached.context == context,
                  pin as? String == cached.analysis.id else {
                throw BridgeError(message: "The requested analysisId is stale or incompatible with refresh, language or speechInput. Read the first page again without analysisId. Do not reuse earlier word IDs.")
            }
            return useCached(cached.analysis)
        }
        let pending: PendingSpeechAnalysis
        if !refresh, let running = pendingSpeechAnalysis, running.context == context {
            pending = running
            if running.shortcutTurn != nil {
                running.shortcutTurn = nil
                liveProgress?.end(running.id)
                turnTiming?.speechPreparationClaimed = true
                recordDiagnostics("speech.shortcutClaimed", turn: currentTurn, fields: [:], includeProject: false)
            }
        } else if !refresh, let cached = speechAnalysis, cached.context == context {
            return useCached(cached.analysis)
        } else {
            pending = try startSpeechAnalysis(context, store: store)
        }
        let waiter = UUID()
        pending.waiters.insert(waiter)
        let pendingID = pending.id
        let pendingTask = pending.task
        defer { releaseSpeechWaiter(waiter, for: pendingID) }
        let analysis = try await withTaskCancellationHandler {
            try await pendingTask.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseSpeechWaiter(waiter, for: pendingID)
            }
        }
        try Task.checkCancellation()
        guard pendingSpeechAnalysis === pending, self.store === store,
              try speechContext(store: store, language: language, mode: mode) == context else {
            throw BridgeError(message: "The project or audio changed during analysis. Analyze the current program again.")
        }
        rememberSpeech(analysis, context: context, store: store)
        lastTranscript = analysis.transcript
        transcriptSequence = store.project.timeline.sourceSequence
        return analysis
    }

    private func rememberSpeech(_ analysis: SpeechEditAnalysis, context: SpeechContext, store: EditorStore) {
        if speechAnalysis?.analysis.id != analysis.id, let log = AgentOperationLog.shared {
            var fields = diagnosticContext(turn: currentTurn)
            fields["language"] = context.language
            fields["speechInput"] = context.mode.rawValue
            fields["videoFrameRate"] = store.project.exportSettings.frameRate.rawValue
            log.recordSpeech(analysis, fields: fields)
        }
        if speechAnalysis?.analysis.id != analysis.id { speechPages = AgentSpeechPages() }
        speechAnalysis = (context, analysis)
        speechThread = currentThread
    }

    /// Preview and commit must resolve the same immutable speech snapshot.
    static func speechCutPlan(_ params: [String: Any], analysis: SpeechEditAnalysis, frameRate: Int) throws
        -> (cuts: [(Double, Double)], evidence: [[String: Any]], pacing: [[String: Any]]) {
        for key in ["wordRanges", "pauses", "pauseGroups", "ranges", "tightenPausesIn"] where params[key] != nil {
            guard params[key] is [[String: Any]] else {
                throw BridgeError(message: "\(key) must be an array of edit objects; nothing was changed.")
            }
        }
        let words = params["wordRanges"] as? [[String: Any]] ?? []
        let pauses = params["pauses"] as? [[String: Any]] ?? []
        let pauseGroups = params["pauseGroups"] as? [[String: Any]] ?? []
        let explicit = params["ranges"] as? [[String: Any]] ?? []
        let narration = params["tightenPausesIn"] as? [[String: Any]] ?? []
        guard !words.isEmpty || !pauses.isEmpty || !pauseGroups.isEmpty || !explicit.isEmpty || !narration.isEmpty else {
            throw BridgeError(message: "Supply wordRanges [{from,to}], pauseGroups [{id,keep}], pauses [{id,keep}], ranges or tightenPausesIn [{start,end}]; nothing was changed.")
        }
        let resolution = try analysis.resolve(wordRanges: words, pauses: pauses,
                                                     pauseGroups: pauseGroups, frameRate: frameRate)
        var ranges = resolution.ranges.map { ["start": $0.start, "end": $0.end] } + explicit
        var cuts = ranges.isEmpty ? [] : try Self.normalizedCuts(ranges, duration: analysis.duration)
        var pacing: [[String: Any]] = []
        if !narration.isEmpty {
            let windows = try Self.normalizedCuts(narration, duration: analysis.duration)
            let preserved = pauses.compactMap { ($0["id"] as? NSNumber)?.intValue }.map {
                let q = analysis.acoustics.quiet[$0]
                return SpeechEditAnalysis.Span(start: q.start, end: q.end)
            } + pauseGroups.compactMap { ($0["id"] as? NSNumber)?.intValue }.map {
                let q = analysis.acoustics.pauseGroups[$0]
                return SpeechEditAnalysis.Span(start: q.start, end: q.end)
            }
            let plan = analysis.tighteningPauses(in: windows.map { .init(start: $0.0, end: $0.1) },
                after: cuts.map { .init(start: $0.0, end: $0.1) }, preserving: preserved, frameRate: frameRate)
            pacing = plan.evidence
            ranges += plan.ranges.map { ["start": $0.start, "end": $0.end] }
            if !ranges.isEmpty { cuts = try Self.normalizedCuts(ranges, duration: analysis.duration) }
        }
        return (cuts, resolution.evidence, pacing)
    }

    /// The full transcript review can span several display frames. Let the
    /// timeline show the resolved intervals while the worker checks joins.
    nonisolated private static func previewSpeech(_ analysis: SpeechEditAnalysis, cuts: [(Double, Double)],
                                                  frameRate: Int) async throws -> SendableParamsBox {
        try Task.checkCancellation()
        let result = analysis.previewCuts(cuts, frameRate: frameRate)
        try Task.checkCancellation()
        return .init(value: result)
    }

    private func cutAnalyzedSpeech(_ params: [String: Any], preview: Bool = false) async throws -> [String: Any] {
        let store = try editingStore()
        try cutRevisions.validate(params["revision"], project: store.project,
                                  durations: recordingDurations(), rippleFrom: nil)
        guard let id = params["analysisId"] as? String, let cached = speechAnalysis, id == cached.analysis.id,
              try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context else {
            throw BridgeError(message: "Speech analysis is missing or stale. Call audio_analyze_edits for the current timeline and use its analysisId; nothing was changed.")
        }
        let analysis = cached.analysis
        let frameRate = store.project.exportSettings.frameRate.rawValue
        let (cuts, evidence, pacing) = try Self.speechCutPlan(params, analysis: analysis, frameRate: frameRate)
        if preview {
            let turn = currentTurn
            timelineActivity.resolve(cuts.map { .init(start: $0.0, end: $0.1) })
            var result = try await Self.previewSpeech(analysis, cuts: cuts, frameRate: frameRate).value
            try Task.checkCancellation()
            guard turn == currentTurn else { throw CancellationError() }
            guard self.store === store, speechAnalysis?.analysis.id == id,
                  store.project.exportSettings.frameRate.rawValue == frameRate,
                  try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context
            else { throw AgentCutRevisions.Conflict.clock }
            if params["tightenPausesIn"] != nil { result["pacing"] = pacing }
            let wideKeeps = evidence.compactMap { item -> [String: Any]? in
                guard let keep = item["keep"] as? Double, keep * Double(frameRate) > 4.01 else { return nil }
                let key = item["pauseGroup"] != nil ? "pauseGroup" : "pause"
                guard let id = item[key] as? Int else { return nil }
                return [key: id, "frames": Int((keep * Double(frameRate)).rounded())]
            }
            if !wideKeeps.isEmpty {
                result["widePauseRequests"] = wideKeeps
                result["keepAdvice"] = "Omit keep to retain two frames total. Reserve longer gaps for specific deliberate holds."
            }
            return result
        }
        if !cuts.isEmpty {
            let blocked = analysis.unsafeSpeechCuts(cuts)
            if !blocked.isEmpty {
                let details = blocked.prefix(8).map { "\($0.start)–\($0.end) [\($0.removed)] \($0.reason)" }
                throw BridgeError(message: "Unsafe speech cuts. Nothing changed. Revise blockedCuts in audio_preview_cuts and resubmit with analysisId. " + details.joined(separator: " "))
            }
        }
        if cuts.isEmpty { return ["removed": 0, "removedSeconds": 0, "outputDuration": outputDuration()] }
        recordDiagnostics("timeline.cut.evidence", turn: currentTurn, fields: [
            "analysisId": id, "evidence": evidence + pacing,
        ])
        let ranges = cuts.map { ["start": $0.0, "end": $0.1] }
        var result = try await cutRanges(ranges, revision: params["revision"], analyzedContext: cached.context)
        result["boundaryEvidence"] = evidence + pacing
        result["timingBasis"] = "Explicit times take priority; otherwise word ranges use recognizer endpoints. Acoustic evidence is advisory."

        return result
    }

    /// The timeline as the AI sees it: every clip with its id and output span.
    private func timelineDescription() throws -> [String: Any] {
        let store = try editingStore()
        let t = store.project.timeline
        let motionNames = HTMLMotionEditing.DisplayNames(assets: t.mediaAssets)
        var main: [[String: Any]] = []
        let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: recordingDurations())
        if let map {
            for s in map.segments {
                var row: [String: Any] = ["id": s.id.uuidString, "start": s.outputStart, "end": s.outputStart + s.outputDuration]
                if !s.isInserted {
                    row["source"] = ["id": s.sourceID.uuidString, "name": store.project.source(s.sourceID)?.name ?? "",
                                     "start": s.sourceStart, "end": s.sourceEnd]
                }
                if s.playbackRate != 1 { row["speed"] = s.playbackRate }
                if let media = s.media { row["inserted"] = media.name; if media.motionPath != nil { row["kind"] = "htmlMotion" } }
                main.append(row)
            }
        }
        func span(_ start: Double, _ end: Double) -> [String: Any] { ["start": start, "end": end] }
        let videos: [[String: Any]] = t.videoClips.map { clip in
            ["id": clip.id.uuidString, "kind": "video", "name": URL(fileURLWithPath: clip.sourcePath).lastPathComponent,
             "start": clip.timing.startTime, "end": clip.timing.endTime, "layerIndex": clip.layerIndex,
             "selected": store.selection == .videoClip(clip.id), "maskShape": clip.maskShape.rawValue,
             "maskCornerRadius": clip.maskCornerRadius, "cameraMode": clip.cameraMode.rawValue]
        }
        let orderedZooms = t.zoomClips.sorted { $0.startTime < $1.startTime }
        let duration = outputDuration()
        let zoomJoins = ZoomTarget.allCases.flatMap { target -> [[String: Any]] in
            let evaluatedZooms = ZoomTransitionResolution.resolve(orderedZooms.filter { $0.target == target }, outputDuration: duration)
            return evaluatedZooms.indices.dropFirst().map { i -> [String: Any] in
                let left = evaluatedZooms[i - 1], right = evaluatedZooms[i]
                let gap = right.startTime - left.endTime
                let continuous = abs(gap) <= ZoomInterpolator.adjacencyTolerance
                let rightEnter = continuous && right.enterDuration <= 0.001
                    ? min(store.project.motion.defaultZoomTransitionDuration, right.duration) : right.enterDuration
                return ["leftId": left.id.uuidString, "rightId": right.id.uuidString,
                    "target": target.rawValue, "gap": gap, "continuous": continuous,
                    "leftExitDuration": left.exitDuration, "rightEnterDuration": rightEnter,
                    "fullFrameHold": continuous ? 0 : max(0, right.startTime - left.endTime - left.exitDuration)]
            }
        }
        return [
            "outputDuration": outputDuration(),
            "revision": try AgentTimelineAccess.revision(store.project),
            "mainTrack": main,
            "editor": editorFocus(store: store, map: map),
            "markers": AgentTimelineAccess.markerRows(store.project, map: map),
            "zooms": t.zoomClips.map { span($0.startTime, $0.endTime).merging(
                ["id": $0.id.uuidString, "target": $0.target.rawValue, "scale": $0.scale, "x": $0.focus.x, "y": $0.focus.y,
                 "enterDuration": $0.enterDuration,
                 "exitDuration": $0.requestedExitDuration(defaultTransition: store.project.motion.defaultZoomTransitionDuration),
                 "easing": $0.easing.rawValue,
                 "automatic": $0.origin == .automatic]) { a, _ in a } },
            "zoomJoins": zoomJoins,
            "zoomTiming": "start begins the entrance; end finishes the hold and starts the return. zoomJoins reports evaluated transitions and time held at 1x before the next entrance. Touching zooms on the same target continue directly from its preceding state. Timing/continuity choices are editable, not automatic merge decisions.",
            "motion3d": t.screenMotionClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "rotationX": $0.target.rotationX, "rotationY": $0.target.rotationY,
                 "rotationZ": $0.target.rotationZ, "scale": $0.target.scale]) { a, _ in a } },
            "highlights": t.mosaicClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "style": $0.style.rawValue,
                 "box": ["x": $0.sourceRect.x, "y": $0.sourceRect.y, "width": $0.sourceRect.width, "height": $0.sourceRect.height]]) { a, _ in a } },
            "overlays": t.animationClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "kind": "motion", "layerIndex": $0.layerIndex, "name": motionNames.name(for: $0.sourcePath)]) { a, _ in a } }
                + t.stickerClips.map { span($0.timing.startTime, $0.timing.endTime).merging(["id": $0.id.uuidString, "kind": "image", "layerIndex": $0.layerIndex]) { a, _ in a } }
                + videos,
            "audio": t.audioClips.map { span($0.timing.startTime, $0.timing.endTime).merging(
                ["id": $0.id.uuidString, "kind": $0.kind.rawValue,
                 "name": URL(fileURLWithPath: $0.sourcePath).deletingPathExtension().lastPathComponent]) { a, _ in a } },
            "subtitles": t.subtitleCues.count,
        ]
    }

    static func normalizedCuts(_ raw: [[String: Any]], duration: Double) throws -> [(Double, Double)] {
        var requested: [(Double, Double)] = []
        for r in raw {
            guard let start = r["start"] as? NSNumber, let end = r["end"] as? NSNumber,
                  CFGetTypeID(start) != CFBooleanGetTypeID(), CFGetTypeID(end) != CFBooleanGetTypeID() else {
                throw BridgeError(message: "Cut endpoints must be numbers in seconds.")
            }
            let a = start.doubleValue, b = end.doubleValue
            guard a.isFinite, b.isFinite, a >= 0, b <= duration + 0.000_01, b - a > 1.0 / 120_000 else {
                throw BridgeError(message: "Every cut must be a finite range within the current program, longer than the timeline precision (1/120000 s); nothing was changed.")
            }
            requested.append((a, min(b, duration)))
        }
        requested.sort { $0.0 < $1.0 }
        var ranges: [(Double, Double)] = []
        for range in requested {
            if let last = ranges.last, range.0 - last.1 <= 1.0 / 120_000 {
                ranges[ranges.count - 1].1 = max(last.1, range.1)
            } else { ranges.append(range) }
        }
        guard !ranges.isEmpty else { throw BridgeError(message: "ranges [{start,end}] (output seconds) are required.") }
        return ranges
    }

    /// The validated non-overlapping ranges run from the end of the
    /// original programme backwards so earlier timestamps remain valid.
    nonisolated static func applyingCuts(_ validatedRanges: [(Double, Double)], to original: RecorderProject,
                                         sourceDurations full: [UUID: TimeInterval],
                                         progress: ((Int) -> Void)? = nil) throws
        -> (timeline: ProjectTimeline, removed: Int, seconds: Double, duration: Double, applied: [(Double, Double)]) {
        var timeline = original.timeline
        var removed = 0, removedSeconds = 0.0
        var appliedRanges: [(Double, Double)] = []
        let transition = original.motion.defaultZoomTransitionDuration
        for (index, range) in validatedRanges.enumerated() {
            let (start, end) = range
            try Task.checkCancellation()
            for edge in [end, start] {
                let currentMap = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full)
                if currentMap.segments.contains(where: { edge > $0.outputStart + 1.0 / 120_000 && edge < $0.outputEnd - 1.0 / 120_000 }) {
                    timeline = try ProjectTimelineEditing.splitPrimarySegment(
                        in: timeline, atOutputTime: edge, newRightSegmentID: UUID(), sourceDurations: full)
                }
            }
            let after = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full)
            let inside = after.segments.filter {
                $0.outputStart >= start - 1.0 / 120_000 && $0.outputEnd <= end + 1.0 / 120_000
            }
            if let first = inside.first, let last = inside.last {
                appliedRanges.append((first.outputStart, last.outputEnd))
            }
            for segment in inside.reversed() {
                try Task.checkCancellation()
                timeline = try ProjectTimelineEditing.removePrimarySegment(
                    from: timeline, segmentID: segment.id, sourceDurations: full, defaultTransitionDuration: transition)
            }
            if !inside.isEmpty { removed += 1; removedSeconds += inside.reduce(0) { $0 + $1.outputDuration } }
            progress?(index + 1)
        }
        let duration = try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full).outputDuration
        return (timeline, removed, removedSeconds, duration, appliedRanges)
    }

    /// Removes output-time ranges from the main track as one edit: each range
    /// is split out and its pieces deleted, latest first so earlier ranges
    /// keep their times; everything after ripples earlier.
    private func cutRanges(_ raw: [[String: Any]], revision: Any? = nil, analyzedContext: SpeechContext? = nil,
                           retries: Int = 2) async throws -> [String: Any] {
        let store = try editingStore()
        guard store.interaction == nil else { throw AgentCutRevisions.Conflict.busy }
        let full = recordingDurations()
        guard !full.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
        let originalMap = try TimelineMap(sourceSequence: store.project.timeline.sourceSequence, sourceDurations: full)
        var ranges = try Self.normalizedCuts(raw, duration: originalMap.outputDuration)
        let first = ranges[0].0
        try cutRevisions.validate(revision, project: store.project, durations: full, rippleFrom: first)
        // Normalize overlaps BEFORE ripple deletion, so one part of the
        // requested original interval cannot be deleted twice at shifted times.
        ranges.reverse()
        let original = store.project
        let reviewSnapshot = speechAnalysis.flatMap { cached in
            (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context ? cached : nil
        }
        let validatedRanges = ranges
        timelineActivity.resolve(validatedRanges.map { .init(start: $0.0, end: $0.1) })
        if AgentOperationLog.shared != nil {
            recordDiagnostics("timeline.cut.resolved", turn: currentTurn, fields: [
                "analysisId": reviewSnapshot?.analysis.id as Any? ?? NSNull(),
                "analysisSnapshotMatched": reviewSnapshot != nil,
                "resolvedRanges": ranges.map { ["start": $0.0, "end": $0.1] },
            ])
        }
        let turn = currentTurn
        // A retry only merges unrelated manual edits into the draft. Do
        // not make the visible counter start from zero a second time.
        let call = retries < 2 ? nil : AgentOperationLog.callID
        let (receipts, writer) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(9))
        let worker = Task.detached(priority: .userInitiated) {
            defer { writer.finish() }
            let total = validatedRanges.count
            // Keep the worker independent of display speed. For long cuts
            // also report during a group, without enqueuing per-frame tasks.
            var next = ContinuousClock.now
            let group = max(1, (total + 7) / 8)
            return try Self.applyingCuts(validatedRanges, to: original, sourceDurations: full) { count in
                guard call != nil else { return }
                if count == total || count.isMultiple(of: group) || ContinuousClock.now >= next {
                    writer.yield(count)
                    next = ContinuousClock.now.advanced(by: .milliseconds(70))
                }
            }
        }
        let (timeline, removed, removedSeconds, duration, appliedRanges) = try await withTaskCancellationHandler {
            if let call {
                try await timelineActivity.streamCuts(receipts, call: call, total: validatedRanges.count, progress: liveProgress)
            }
            return try await worker.value
        } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard currentTurn == turn else { throw CancellationError() }
        guard self.store === store, recordingDurations() == full else { throw AgentCutRevisions.Conflict.clock }
        guard store.interaction == nil else { throw AgentCutRevisions.Conflict.busy }
        if let context = analyzedContext, try speechContext(store: store, language: context.language, mode: context.mode) != context {
            throw AgentCutRevisions.Conflict.clock
        }
        if store.project != original {
            // Never install a computed copy of the timeline over a newer edit.
            // Rerun only the local split/ripple calculation on the latest value.
            try AgentCutRevisions.validateChanges(from: original, to: store.project, rippleFrom: first)
            guard retries > 0 else { throw AgentCutRevisions.Conflict.busy }
            return try await cutRanges(raw, revision: revision, analyzedContext: analyzedContext, retries: retries - 1)
        }
        var cutReview: [String: Any] = ["available": false, "reason": "No matching speech analysis for the pre-cut audio."]
        if let cached = reviewSnapshot,
           (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context {
            cutReview = cached.analysis.cutReview(cuts: appliedRanges.map { .init(start: $0.0, end: $0.1) },
                before: originalMap, after: try TimelineMap(sourceSequence: timeline.sourceSequence, sourceDurations: full),
                frameRate: store.project.exportSettings.frameRate.rawValue)
        }
        if removed > 0 {
            try store.replaceTimeline(with: timeline, actionName: "AI 剪辑")
            timelineActivity.committedCuts(appliedRanges, duration: duration, revision: store.timelineRevision)
        }
        let applied = appliedRanges.reversed().map { ["start": $0.0, "end": $0.1] }
        let sourceSpans = appliedRanges.reversed().flatMap { start, end in
            originalMap.segments.compactMap { segment -> [String: Any]? in
                let a = max(start, segment.outputStart), b = min(end, segment.outputEnd)
                guard b > a else { return nil }
                var row: [String: Any] = ["segmentId": segment.id.uuidString, "start": a, "end": b,
                    "sourceStart": segment.sourceStart + (a - segment.outputStart) * segment.playbackRate,
                    "sourceEnd": segment.sourceStart + (b - segment.outputStart) * segment.playbackRate]
                if let media = segment.media { row["mediaPath"] = media.path }
                else { row["sourceId"] = segment.sourceID.uuidString }
                return row
            }
        }
        recordDiagnostics("timeline.cut.applied", turn: currentTurn, fields: [
            "appliedRanges": applied, "sourceSpans": sourceSpans, "outputDuration": duration,
            "removedSeconds": removedSeconds, "cutReview": cutReview,
        ])
        let nextRevision = try AgentTimelineAccess.revision(store.project)
        cutRevisions.remember(nextRevision, project: store.project, durations: full)
        return ["removed": removed, "removedSeconds": removedSeconds, "outputDuration": duration,
                "appliedRanges": applied, "sourceSpans": sourceSpans, "cutReview": cutReview,
                "revision": nextRevision]
    }

    /// Deletes clips of any kind by id, as one edit.
    private func removeClips(_ ids: [UUID]) throws -> [String: Any] {
        let store = try editingStore()
        guard !ids.isEmpty else { throw BridgeError(message: "ids are required (from timeline.get).") }
        let wanted = Set(ids)
        var t = store.project.timeline
        let removedVisual = t.animationClips.contains { wanted.contains($0.id) }
            || t.stickerClips.contains { wanted.contains($0.id) }
            || t.videoClips.contains { wanted.contains($0.id) }
        let before = t.zoomClips.count + t.screenMotionClips.count + t.cameraMotionClips.count + t.mosaicClips.count + t.animationClips.count
            + t.stickerClips.count + t.videoClips.count + t.audioClips.count + t.subtitleCues.count
        try t.removeMotionClips(
            zooms: Set(t.zoomClips.lazy.map(\.id).filter(wanted.contains)),
            screens: Set(t.screenMotionClips.lazy.map(\.id).filter(wanted.contains)),
            cameras: Set(t.cameraMotionClips.lazy.map(\.id).filter(wanted.contains)),
            defaultReturn: store.project.motion.defaultZoomTransitionDuration
        )
        t.mosaicClips.removeAll { wanted.contains($0.id) }
        t.animationClips.removeAll { wanted.contains($0.id) }
        t.stickerClips.removeAll { wanted.contains($0.id) }
        t.videoClips.removeAll { wanted.contains($0.id) }
        t.audioClips.removeAll { wanted.contains($0.id) }
        t.subtitleCues.removeAll { wanted.contains($0.id) }
        var removed = before - (t.zoomClips.count + t.screenMotionClips.count + t.cameraMotionClips.count + t.mosaicClips.count + t.animationClips.count
            + t.stickerClips.count + t.videoClips.count + t.audioClips.count + t.subtitleCues.count)
        let full = recordingDurations()
        if !full.isEmpty, case let .edited(segments) = t.sourceSequence {
            for segment in segments where wanted.contains(segment.id) {
                t = try ProjectTimelineEditing.removePrimarySegment(
                    from: t, segmentID: segment.id, sourceDurations: full,
                    defaultTransitionDuration: store.project.motion.defaultZoomTransitionDuration)
                removed += 1
            }
        }
        guard removed == wanted.count else {
            throw BridgeError(message: "Some clips are missing or unavailable. Nothing was removed. Read timeline_get again.")
        }
        if removedVisual { t.organizeVisualLayers() }
        let previous = store.project.timeline
        try store.replaceTimeline(with: t, actionName: "AI 删除片段")
        timelineActivity.locateClips(wanted, in: store, durations: full, removedFrom: previous)
        return ["removed": removed]
    }

    /// Recorded pointer events mapped to output time (cut spans dropped).
    private func pointerEvents(from: Double?, to: Double?, kinds: [String]) -> [[String: Any]] {
        guard let store, !recordingDurations().isEmpty,
              let map = try? TimelineMap(sourceSequence: store.project.timeline.sourceSequence,
                                         sourceDurations: recordingDurations()) else { return [] }
        let wantsClicks = kinds.contains("click")
        let wantsMoves = kinds.contains("move")
        var result: [[String: Any]] = []
        for segment in map.mapPointerEventSegments(eventsBySource: pointerEventsBySource()) {
            var lastMove = -1.0
            for event in segment.events {
                let click = event.kind != PointerEventKind.move
                let time = event.time
                guard (click && wantsClicks) || (!click && wantsMoves) else { continue }
                if let from, time < from { continue }
                if let to, time > to { break }
                if !click {
                    guard time - lastMove >= 0.5 else { continue }
                    lastMove = time
                }
                result.append([
                    "t": (time * 100).rounded() / 100,
                    "kind": click ? "click" : "move",
                    "x": (event.location.x * 1000).rounded() / 1000,
                    "y": (event.location.y * 1000).rounded() / 1000,
                    "source": segment.sourceID.uuidString,
                    "segmentId": segment.id.uuidString,
                ])
                if result.count >= 600 { return result }
            }
        }
        return result
    }

    private static let settingKeys = ["canvas", "camera", "audio", "motion", "cursorStyle", "exportSettings"]

    private struct SettingsPayload: Encodable {
        let canvas: CanvasStyle
        let camera: CameraStyle
        let audio: AudioStyle
        let motion: MotionStyle
        let cursorStyle: CursorStyle
        let exportSettings: ExportSettings
    }

    private func settingsJSON() throws -> [String: Any] {
        let project = try editingStore().project
        let payload = SettingsPayload(
            canvas: project.canvas,
            camera: project.camera,
            audio: project.audio,
            motion: project.motion,
            cursorStyle: project.cursorStyle,
            exportSettings: project.exportSettings
        )
        let data = try JSONEncoder().encode(payload)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func canvasReview(_ params: [String: Any]) async throws -> [String: Any] {
        let store = try editingStore()
        let project = store.project
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles,
              prepared.request.matchesPreparationManifests(project),
              let package = projectPackageURL(), let workspace = workspaceURL else {
            throw BridgeError(message: "Media for the current project is still preparing.")
        }
        let revision = try AgentTimelineAccess.revision(project)
        if let supplied = params["revision"], supplied as? String != revision {
            throw BridgeError(message: "Stale revision. Read the current timeline before comparing frames.")
        }
        let times = try AgentCanvasReview.times(params["times"], duration: prepared.outputDuration)
        let items = times.map { AgentCanvasReview.Item(outputTime: $0,
            sample: SpeechScreenReview.sample(at: $0, media: prepared.composition)) }
        let call = AgentOperationLog.callID
        let sheet = try await AgentCanvasReview.render(items) { [weak liveProgress, weak timelineActivity] completed, time in
            guard let call else { return }
            if let time { timelineActivity?.reviewed(time, call: call) }
            liveProgress?.measured(call, completed: completed, total: items.count)
        }
        try Task.checkCancellation()
        guard self.store === store, store.project == project, projectPackageURL() == package,
              playback?.preparedMedia?.generation == prepared.generation, workspaceURL == workspace else {
            throw BridgeError(message: "Project changed during screen review. Read the current timeline and retry.")
        }
        let path = workspace.appendingPathComponent("preview-source-\(UUID().uuidString).jpg")
        try sheet.jpeg.write(to: path, options: .atomic)
        cutRevisions.remember(revision, project: project, durations: recordingDurations())
        let frames = items.enumerated().map { index, item -> [String: Any] in
            var row: [String: Any] = ["index": index + 1, "time": item.outputTime]
            if let sample = item.sample, let actual = sheet.actualTimes[index] {
                row["segmentId"] = sample.segment.uuidString
                row["sourceTime"] = sample.time
                row["decodedSourceTime"] = actual
            } else {
                row["unavailable"] = true
            }
            return row
        }
        return ["revision": revision, "view": "source", "path": path.path, "columns": sheet.columns,
                "available": sheet.actualTimes.compactMap { $0 }.count, "frames": frames,
                "basis": "Primary source samples in request order, not composited. Labels are requested output seconds. Check N/A, geometry, overlays and exact cuts with canvas_snapshot."]
    }

    private func canvasSnapshot(_ params: [String: Any]) async throws -> [String: Any] {
        let allowed = Set(["time", "view", "maxDimension"])
        guard Set(params.keys).isSubset(of: allowed) else {
            throw BridgeError(message: "canvas_snapshot accepts time, view (canvas/source), and maxDimension.")
        }
        for key in ["time", "maxDimension"] where params[key] != nil && !(params[key] is NSNumber) {
            throw BridgeError(message: "\(key) must be a number.")
        }
        let store = try editingStore()
        let project = store.project
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles,
              prepared.request.matchesPreparationManifests(project),
              let canvas = canvasSize(), canvas.width > 0, canvas.height > 0,
              let package = projectPackageURL(), let workspace = workspaceURL else {
            throw BridgeError(message: "Media for the current project is still preparing.")
        }
        let requested = (params["time"] as? NSNumber)?.doubleValue ?? playback?.outputTime ?? 0
        let maxDimension = (params["maxDimension"] as? NSNumber)?.doubleValue ?? 1280
        let view = params["view"] as? String ?? "canvas"
        guard requested.isFinite, requested >= 0, requested <= prepared.outputDuration,
              maxDimension.isFinite, maxDimension >= 64, maxDimension <= 8192,
              ["canvas", "source"].contains(view) else {
            throw BridgeError(message: "time must be within the program; view is canvas/source; maxDimension is 64...8192 pixels.")
        }
        let time = min(requested, prepared.outputDuration.nextDown)
        timelineActivity.resolve([.init(start: time, end: time)])
        let revision = try AgentTimelineAccess.revision(project)
        let durations = recordingDurations()
        let backgrounds = Dictionary(uniqueKeysWithValues: project.sceneBackgroundSources.compactMap { source -> (String, URL)? in
            guard let key = source.sceneResourceKey, let url = snapshotWallpaperURL(source) else { return nil }
            return (key, url)
        })
        let cursors: [CursorAssetID: CursorRenderSource] = view == "source"
            ? [:]
            : CursorAssetLibrary.renderSourcesByAssetID
        let name = "preview-\(view)-\(revision.prefix(12))-\(UUID().uuidString).png"
        let path = workspace.appendingPathComponent(name)
        let renderer = AgentCanvasSnapshot(project: project, media: prepared.composition, canvas: canvas,
            backgrounds: backgrounds, cursors: cursors, package: package)
        let task = Task.detached(priority: .userInitiated) {
            let result = try await renderer.render(at: time, sourceOnly: view == "source", maxDimension: maxDimension)
            try Task.checkCancellation()
            guard let png = NSBitmapImageRep(cgImage: result.image).representation(using: .png, properties: [:]) else {
                throw BridgeError(message: "Could not encode the snapshot.")
            }
            try png.write(to: path, options: .atomic)
            return result
        }
        let snapshot = try await withTaskCancellationHandler { try await task.value } onCancel: {
            renderer.cancel(); task.cancel()
        }
        try Task.checkCancellation()
        guard self.store === store, projectPackageURL() == package else {
            try? FileManager.default.removeItem(at: path)
            throw BridgeError(message: "The open project changed during the snapshot.")
        }
        let screen = snapshot.scene.screen
        func point(_ value: CompositionPoint) -> [String: Double] { ["x": value.x, "y": value.y] }
        func rect(_ value: CompositionRect) -> [String: Double] {
            ["x": value.x, "y": value.y, "width": value.width, "height": value.height]
        }
        let content = screen.sourceContentRect
        let contentCorners = [CompositionPoint(x: content.x, y: content.y),
            CompositionPoint(x: content.x + content.width, y: content.y),
            CompositionPoint(x: content.x + content.width, y: content.y + content.height),
            CompositionPoint(x: content.x, y: content.y + content.height)]
        var result: [String: Any] = ["path": path.path, "width": snapshot.image.width, "height": snapshot.image.height,
            "view": view, "requestedTime": requested, "time": time, "revision": revision,
            "projectChangedDuringRead": store.project != project, "segmentId": snapshot.segmentID.uuidString,
            "geometry": ["canvasWidth": snapshot.scene.canvasSize.width, "canvasHeight": snapshot.scene.canvasSize.height,
                         "recordingCrop": ["x": screen.sourceCrop.x, "y": screen.sourceCrop.y,
                                           "width": screen.sourceCrop.width, "height": screen.sourceCrop.height],
                         "screenQuad": screen.projectedQuad.corners.map(point),
                         "contentQuad": contentCorners.compactMap { screen.projectedQuad.project($0, from: screen.projectionRect) }.map(point),
                         "coordinates": "Canvas pixel coordinates, top-left origin. source view is the uncropped recording; zoom/highlight coordinates use that recording, not the canvas."] as [String: Any]]
        if let camera = snapshot.scene.camera { result["cameraRect"] = rect(camera.rect) }
        if view == "canvas", let subtitle = snapshot.scene.subtitle {
            let size = CGSize(width: snapshot.scene.canvasSize.width, height: snapshot.scene.canvasSize.height)
            if let bounds = SubtitleRasterizer.boxRect(for: subtitle, canvasSize: size) {
                result["subtitleRestingRect"] = ["x": bounds.minX, "y": bounds.minY,
                                                 "width": bounds.width, "height": bounds.height]
                result["subtitleCueId"] = subtitle.cueID.uuidString
            }
        }
        if let sourceID = snapshot.sourceID { result["sourceId"] = sourceID.uuidString }
        if let actual = snapshot.decodedSourceTime { result["decodedSourceTime"] = actual }
        if self.store === store { cutRevisions.remember(revision, project: project, durations: durations) }
        return result
    }

    /// Deep-merges a patch into the whole-video settings; the result must
    /// decode and validate, or nothing changes.
    private func applySettings(_ patch: [String: Any]) throws -> [String: Any] {
        let store = try editingStore()
        let unknown = patch.keys.filter { !Self.settingKeys.contains($0) }
        guard unknown.isEmpty else {
            throw BridgeError(message: "Unknown settings: \(unknown.joined(separator: ", ")). Allowed: \(Self.settingKeys.joined(separator: ", ")).")
        }
        let data = try JSONEncoder().encode(store.project)
        guard var all = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        func merge(_ base: Any?, _ change: Any) -> Any {
            guard let b = base as? [String: Any], let c = change as? [String: Any] else { return change }
            var out = b
            for (k, v) in c { out[k] = merge(b[k], v) }
            return out
        }
        for (key, value) in patch { all[key] = merge(all[key], value) }
        let merged = try JSONSerialization.data(withJSONObject: all)
        let next: RecorderProject
        do { next = try JSONDecoder().decode(RecorderProject.self, from: merged) }
        catch { throw BridgeError(message: "That patch does not fit the settings shape: \(error.localizedDescription)") }
        // Verify that every patched leaf key actually exists on RecorderProject
        // so misspelled nested keys fail fast instead of silently succeeding.
        if let reencoded = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(next)) as? [String: Any] {
            var dropped: [String] = []
            func verifyKeys(_ patchNode: [String: Any], against modelNode: [String: Any], prefix: String) {
                for (key, value) in patchNode {
                    let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                    guard let existing = modelNode[key] else {
                        dropped.append(path)
                        continue
                    }
                    if let subPatch = value as? [String: Any], let subModel = existing as? [String: Any] {
                        verifyKeys(subPatch, against: subModel, prefix: path)
                    }
                }
            }
            verifyKeys(patch, against: reencoded, prefix: "")
            if !dropped.isEmpty {
                throw BridgeError(message: "Unknown setting field(s): \(dropped.joined(separator: ", ")). Read settings_get to inspect valid keys.")
            }
        }
        do { try ProjectValidator.validate(next) }
        catch { throw BridgeError(message: "Refused: \(error.localizedDescription)") }
        try store.replaceProject(with: next, actionName: "AI 调整全片设置")
        return try settingsJSON()
    }

    static func specialistGuide(for topic: String) -> String? {
        let lower = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A product question can name a specialist feature without asking for edits.
        let help = ["使用说明", "怎么", "如何", "在哪", "哪里", "快捷键", "面板", "按钮", "菜单",
                    "how ", "where ", "manual", "shortcut", "panel", "menu"]
        if help.contains(where: lower.contains) { return nil }
        // “口播包装” and “字幕动效” describe the subject of a motion request.
        if ["包装", "动效", "音效", "配乐", "配音", "环境声", "生成音频", "motion", "packaging",
            "sound", "audiogen", "voiceover", "music", "sfx"].contains(where: lower.contains) {
            return "Skill-MotionPackaging"
        }
        if ["口播", "speech", "停顿", "去废话", "剪辑规范"].contains(where: lower.contains) {
            return "Skill-SpeechCut"
        }
        if ["字幕", "subtitle", "caption"].contains(where: lower.contains) { return "Skill-Subtitles" }
        if lower.contains("模板") {
            return "Skill-MotionPackaging"
        }
        return nil
    }

    /// The app's own manual and on-demand specialist skill sub-guides.
    static func appHelp(topic: String?) -> [String: Any] {
        func readResource(_ name: String) -> String? {
            Bundle.main.url(forResource: name, withExtension: "md", subdirectory: "Agent")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        let rawTopic = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let name = specialistGuide(for: rawTopic), let doc = readResource(name) {
            return ["guide": doc, "source": "\(name).md"]
        }
        let guide = readResource("DogSC-Guide") ?? ""
        guard !rawTopic.isEmpty else {
            return ["guide": guide, "specialistTopics": ["口播剪辑", "字幕", "动效包装"]]
        }
        // Sections whose heading or text mention the topic, else the whole guide.
        let sections = guide.components(separatedBy: "\n## ").filter { $0.localizedCaseInsensitiveContains(rawTopic) }
        return ["guide": sections.isEmpty ? guide : sections.map { "## " + $0 }.joined(separator: "\n")]
    }

    private static func stepTime(_ method: String, _ p: [String: Any], _ result: Any) -> Double? {
        switch method {
        case "html.create":
            return (result as? [String: Any])?["start"] as? Double
        case "timeline.addAudio", "timeline.addVideo", "timeline.addSticker", "timeline.insertBlack",
             "zoom.add", "motion3d.add", "highlight.add", "marker.add":
            return (p["start"] as? NSNumber)?.doubleValue ?? 0
        case "canvas.snapshot":
            return (result as? [String: Any])?["time"] as? Double
        case "sound.create":
            return (p["start"] as? NSNumber)?.doubleValue
        default: return nil
        }
    }

    /// A short technical line under the step title.
    private static func stepDetail(_ method: String, _ p: [String: Any], _ result: Any) -> String? {
        func n(_ key: String) -> Double? { (p[key] as? NSNumber)?.doubleValue }
        switch method {
        case "timeline.addAudio", "timeline.addVideo", "timeline.insertBlack":
            let start = n("start") ?? 0
            if let d = n("duration") { return span(start, start + d) }
            return clock(start)
        case "marker.add":
            guard let start = n("start") else { return nil }
            return n("end").map { span(start, $0) } ?? clock(start)
        case "app.help": return p["topic"] as? String
        case "html.create":
            guard let data = result as? [String: Any], let start = data["start"] as? Double,
                  let length = data["duration"] as? Double else { return nil }
            return span(start, start + length)
        case "media.import":
            return ((p["paths"] as? [String]) ?? []).map { ($0 as NSString).lastPathComponent }.prefix(3).joined(separator: "、")
        case "subtitles.style":
            return p.keys.sorted().joined(separator: " · ")
        default:
            return nil
        }
    }

    struct WordLine {
        let from: Int; let to: Int; let text: String?; let secondary: String?
        var start: Double? = nil
        var end: Double? = nil
        var holdToNext: Bool? = nil
        var keepInterjection = false
    }

    /// Only transcript wording can be split locally. Translations and rewrites
    /// need the caller to supply text for each resulting word range.
    static func splitAtSpeechPauses(_ lines: [WordLine], alignment: SpeechSubtitleAlignment) throws -> [WordLine] {
        var result: [WordLine] = []
        var needsText: [String] = []
        for line in lines {
            let breaks = alignment.internalBreaks(in: line.from...line.to)
            guard !breaks.isEmpty else { result.append(line); continue }
            let starts = [line.from] + breaks
            let ends = breaks.map { $0 - 1 } + [line.to]
            if line.text != nil || line.secondary != nil {
                needsText.append(zip(starts, ends).map { "\($0)-\($1)" }.joined(separator: ", "))
                continue
            }
            for (from, to) in zip(starts, ends) {
                result.append(WordLine(from: from, to: to, text: nil, secondary: nil,
                    start: from == line.from ? line.start : nil,
                    end: to == line.to ? line.end : nil,
                    holdToNext: to == line.to ? line.holdToNext : (line.holdToNext ?? true)))
            }
        }
        guard needsText.isEmpty else {
            throw BridgeError(message: "Split these inclusive word ranges at the measured pauses and supply each range's own translation or text override: "
                + needsText.joined(separator: "; ") + ". Resubmit the complete cue list. Nothing was written.")
        }
        return result
    }

    /// Use the supplied aligned word endpoints or exact cue overrides. Display
    /// text cleanup and translation do not recompute those times.
    static func timed(_ lines: [WordLine], words: [SystemTranscriber.Word],
                      alignment: SpeechSubtitleAlignment? = nil, programDuration: Double? = nil) -> [SubtitleCue] {
        let transcriptText = words.map { $0.displayText ?? $0.text }
        let wording = alignment?.captionWording ?? SubtitleText.removingSpeechFillers(transcriptText)
        let captionText = SubtitleText.censoredSpeechTokens(wording)
        var cues = lines.map { line in
            let range = line.from...line.to
            let voiced = range.filter { SpeechEditAnalysis.isSpoken(wording[$0]) }
            var firstIndex = voiced.first ?? line.from, lastIndex = voiced.last ?? line.to
            // A spelling fix inside a line shouldn't reinstate a discarded
            // filler at its edge. Honor explicit restorations independently.
            if let override = line.text {
                let literal = override.filter { $0.isLetter || $0.isNumber }
                let raw = range.filter { SpeechEditAnalysis.isSpoken(words[$0].text) }
                if let first = raw.first, first < firstIndex,
                   literal.hasPrefix(words[first].text.filter({ $0.isLetter || $0.isNumber })) { firstIndex = first }
                if let last = raw.last, last > lastIndex,
                   literal.hasSuffix(words[last].text.filter({ $0.isLetter || $0.isNumber })) { lastIndex = last }
            }
            let first = words[firstIndex], last = words[lastIndex]
            let reference = transcriptText[range].joined()
            // An ASR correction or translation alone must not turn a
            // filtered hesitation into an entire caption.
            let override = line.text.map { SubtitleText.preservingNumericNotation($0, from: reference) }
            let fillerOnly = voiced.isEmpty && !line.keepInterjection && override.map {
                !SpeechEditAnalysis.isSpoken(SubtitleText.removingSpeechFillers([$0]).joined())
            } == true
            let primary = fillerOnly ? "" : (override ?? captionText[range].joined())
            let bounds = alignment?.bounds(from: firstIndex, to: lastIndex)
            let onset = bounds?.start ?? first.start
            let start = max(onset, line.start ?? onset)
            let end = line.end ?? bounds?.end ?? last.end
            return SubtitleCue(timing: OverlayTiming(startTime: start, duration: end - start),
                text: SubtitleText.speechDisplay(primary),
                secondaryText: line.secondary.map {
                    SubtitleText.speechDisplay(SubtitleText.preservingNumericNotation($0, from: reference))
                }.flatMap { $0.isEmpty ? nil : $0 })
        }
        // Use the next *visible* onset. An omitted filler must not cap the
        // previous cue or make us extend a caption into another visible line.
        let programEnd = programDuration ?? words.last?.end ?? 0
        var nextStart: Double?
        for i in cues.indices.reversed() where !cues[i].text.isEmpty {
            let timing = cues[i].timing
            defer { nextStart = timing.startTime }
            guard lines[i].end == nil, lines[i].holdToNext != false, timing.duration > 0 else { continue }
            let limit = min(nextStart ?? programEnd, programEnd)
            guard timing.endTime < limit else { continue }
            let count = cues[i].text.lazy.filter { $0.isLetter || $0.isNumber }.prefix(7).count
            let minimum: Double = switch count {
            case 1...2: 0.6
            case 3...4: 0.8
            case 5...6: 1.0
            default: 0
            }
            // Extend into unused time first. Only then measure the remaining
            // gap, and only bridge to a real cue, never to the end of the file.
            var end = min(limit, max(timing.endTime, timing.startTime + minimum))
            if let nextStart, nextStart <= programEnd, nextStart - end <= 0.200_001 {
                end = nextStart
            }
            if end > timing.endTime { cues[i].timing.duration = end - timing.startTime }
        }
        return cues
    }

    /// Explicit edge cleanup stays inside each cue and never reassigns words.
    static func settled(_ cues: [SubtitleCue], speech: SpeechActivity?) -> [SubtitleCue] {
        guard let speech, let acoustics = try? SpeechAcousticEvidence(subtitleActivity: speech) else { return cues }
        return cues.map { original in
            var cue = original
            let bounds = SpeechSubtitleAlignment.refined(start: cue.timing.startTime, end: cue.timing.endTime,
                first: .init(start: cue.timing.startTime, end: cue.timing.endTime, text: ""), acoustics: acoustics)
            cue.timing = OverlayTiming(startTime: bounds.start, duration: bounds.end - bounds.start)
            return cue
        }
    }

    private static func validateSubtitleTimes(_ cues: [SubtitleCue], duration: Double) throws {
        var previousEnd: Double = 0
        var ids = Set<UUID>()
        for (index, cue) in cues.sorted(by: { $0.timing.startTime < $1.timing.startTime }).enumerated() {
            let timing = cue.timing
            guard timing.startTime.isFinite, timing.duration.isFinite, timing.startTime >= 0,
                  timing.duration > 0, timing.endTime <= duration + 0.05,
                  timing.startTime >= previousEnd - 0.000_5, ids.insert(cue.id).inserted else {
                throw BridgeError(message: "cue \(index): invalid, overlapping or out-of-program times; nothing was written.")
            }
            previousEnd = timing.endTime
        }
    }

    private func call(_ method: String, _ p: [String: Any], external: Bool = false) async throws -> Any {
        try Task.checkCancellation()
        // Each call runs as a task the user's Stop can cancel (long renders
        // check for cancellation between frames).
        final class Box: @unchecked Sendable { let value: Any; init(_ v: Any) { value = v } }
        nonisolated(unsafe) let params = p
        let id = UUID()
        let turn = currentTurn
        let startedAt = ProcessInfo.processInfo.systemUptime
        if turn != nil {
            turnTiming?.begin(id, at: startedAt)
            let name = (method == "html.create" || method == "sound.create") ? p["name"] as? String : nil
            liveProgress?.begin(id, method: method, detail: name)
        }
        if turn != nil || external {
            // Listing everything or generating a file for the bin has no
            // timeline position. Leave the current visual focus untouched.
            if (method != "timeline.inspect" || (p["ids"] as? [String])?.isEmpty == false),
               (method != "sound.create" || p["start"] != nil) {
                timelineActivity.begin(turn: turn ?? id, call: id, method: method, duration: outputDuration(),
                                       revision: store?.timelineRevision ?? 0)
            }
        }
        var terminal = AgentTimelineWork.Phase.failed
        defer {
            if let turn, turn == currentTurn {
                turnTiming?.end(id, hasEdits: store?.agentBatchHasEdits == true)
                liveProgress?.end(id)
            }
            if turn != nil || external {
                timelineActivity.finish(id, phase: terminal)
            }
        }
        recordDiagnostics("tool.started", turn: turn, fields: [
            "callId": id.uuidString, "method": method, "parameters": p,
        ])
        let task = Task { @MainActor in
            try await AgentOperationLog.$callID.withValue(id) {
                try await EditorStore.$isAgentMutation.withValue(true) {
                    try Task.checkCancellation()
                    if external, method == "video.export" {
                        try AgentProjectCommands.validateTarget(params, current: self.projectPackageURL())
                    }
                    let result = try await self.execute(method, params)
                    guard method == "project.summary" || method == "html.create" || method == "html.update",
                          var response = result as? [String: Any], let store = self.store else {
                        return Box(result)
                    }
                    // The write and its expensive visual checks finish at
                    // different times. A stop during review keeps this edit.
                    if method != "project.summary", turn == self.currentTurn, !Task.isCancelled {
                        if !external { self.report(method, params, result, call: id) }
                        self.timelineActivity.finish(id, phase: .succeeded)
                    }
                    let motions = response["motions"] as? [[String: Any]] ?? Self.motionSummary(store.project.timeline)
                    let placements = motions.compactMap(AgentMotionPatterns.Placement.init)
                    let viewport = self.canvasSize().map { HTMLMotionRenderer.viewport(for: $0) }
                        ?? CGSize(width: 1920, height: 1080)
                    let path = response["path"] as? String
                    // Review newly authored HTML as soon as it lands. Reading a
                    // project is passive unless a motion review was requested.
                    if (path != nil && p["html"] != nil) || (method == "project.summary" && p["reviewMotions"] as? Bool == true) {
                        response["motionReview"] = await self.motionReview.report(for: motions, in: store.project.timeline,
                            viewport: viewport, path: path, instance: (response["clipId"] ?? response["segmentId"]) as? String
                        ) { start, duration in
                            guard !external, !Task.isCancelled, let turn, turn == self.currentTurn else { return }
                            self.liveProgress?.replace(id, method: "html.preview", detail: Self.span(start, start + duration))
                        }
                    }
                    let joins = AgentMotionPatterns.joins(placements, involving: path)
                    if !joins.isEmpty { response["motionJoins"] = joins }
                    if let path {
                        // Read the actual placements after creation, reuse or revision.
                        // A user-supplied soundtrack can override the HTML's score.
                        let placed = motions.filter { motion in
                            guard motion["path"] as? String == path else { return false }
                            if let id = response["clipId"] as? String { return motion["clipId"] as? String == id }
                            if let id = response["segmentId"] as? String { return motion["segmentId"] as? String == id }
                            return true
                        }
                        var sound: [String: Any] = ["placements": placed.count,
                            "attached": placed.filter { $0["hasSoundtrack"] as? Bool == true }.count]
                        if let html = p["html"] as? String, let cues = try? MotionSoundScore.readCues(in: html) {
                            sound["scoreCues"] = cues.count
                            if placed.count == 1, let item = placed.first, let duration = item["duration"] as? Double {
                                let start = item["sourceStart"] as? Double ?? 0
                                let end = start + duration * (item["playbackRate"] as? Double ?? 1)
                                sound["startsInRange"] = cues.filter { $0.volume > 0 && $0.at >= start && $0.at < end }.count
                            }
                        }
                        response["motionSound"] = sound
                    }
                    let matches = await self.motionPatterns.matches(placements, involving: path, viewport: viewport)
                    if method == "project.summary" || !matches.isEmpty {
                        response["motionPatterns"] = matches.map(\.json)
                    }
                    return Box(response)
                }
            }
        }
        running[id] = { task.cancel() }
        defer { running[id] = nil }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }.value
            guard !task.isCancelled else { throw CancellationError() }
            terminal = .succeeded
            recordDiagnostics("tool.finished", turn: turn, fields: [
                "callId": id.uuidString, "method": method, "status": "succeeded",
                "durationMS": (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000,
                "result": result,
            ])
            if !external, turn == currentTurn, method != "html.create", method != "html.update" {
                report(method, p, result, call: id)
            }
            return result
        } catch {
            if task.isCancelled || error is CancellationError {
                terminal = .cancelled
            } else if let turn, turn == currentTurn, let stepHandler {
                // Record an unsuccessful attempt in sequence without exposing
                // raw tool arguments, local paths or provider error payloads.
                let title = switch method {
                case "canvas.review", "canvas.snapshot": appLocalized("未能读取画面")
                case "timeline.get", "timeline.inspect": appLocalized("未能读取时间线")
                case "audio.previewCuts": appLocalized("未能预览口播剪辑")
                case "timeline.cut": appLocalized("未应用剪切")
                case "audio.analyzeEdits", "audio.transcribe": appLocalized("未能分析口播")
                case "audio.export": appLocalized("未能导出节目音频")
                case "html.create", "html.update": appLocalized("未能写入动效")
                case "html.preview": appLocalized("未能生成动效预览")
                default: appLocalized("操作未完成")
                }
                let detail = (error as? AgentCutRevisions.Conflict).map { appLocalized($0.detail) }
                    ?? timelineActivity.active.first { $0.call == id }?.historyDetail
                stepHandler(.init(title: title, detail: detail, done: false, method: method))
            }
            let failure = error as NSError
            recordDiagnostics("tool.finished", turn: turn, fields: [
                "callId": id.uuidString, "method": method,
                "status": task.isCancelled || error is CancellationError ? "cancelled" : "failed",
                "durationMS": (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000,
                "error": ["message": error.localizedDescription, "domain": failure.domain, "code": failure.code],
            ])
            throw error
        }
    }

    private var running: [UUID: () -> Void] = [:]

    /// Cancels whatever DogSC is still doing for the stopped turn.
    func cancelRunning() {
        externalFeedbackExpiry?.cancel()
        turnStopping = currentTurn != nil
        cancelShortcutPreparation()
        timelineActivity.cancelAll()
        // A cancelled writer is still draining until call's defer runs.
        running.values.forEach { $0() }
    }

    /// Build read-only evidence away from the editor. The caller verifies
    /// the project and speech snapshot again before publishing this page.
    nonisolated private static func speechPage(_ analysis: SpeechEditAnalysis, query: AgentSpeechPages.Query,
                                                cached: AgentSpeechPages.Page?) async throws
        -> (SendableJSONBox, AgentSpeechPages.Page) {
        try Task.checkCancellation()
        if let cached, let data = try? JSONSerialization.jsonObject(with: cached.data) as? [String: Any] {
            return (.init(value: data), cached)
        }
        let result: [String: Any], end: Double
        if query.review {
            (result, end) = try analysis.reviewPage(from: query.from, through: query.limit,
                frameRate: query.frameRate, includeWords: query.words)
        } else {
            result = analysis.description(from: query.from, to: query.limit, includeWords: query.words,
                                          includeWaveform: query.waveform, frameRate: query.frameRate)
            end = query.limit
        }
        let bytes = try JSONSerialization.data(withJSONObject: result)
        return (.init(value: result), .init(query: query, end: end, data: bytes))
    }

    private func reviewSpeech(_ analysis: SpeechEditAnalysis, mode: SpeechInputMode, store: EditorStore,
                              query: AgentSpeechPages.Query, includeScreen: Bool) async throws -> [String: Any] {
        func validate() throws {
            try Task.checkCancellation()
            guard self.store === store, let cached = speechAnalysis, analysis.id == cached.analysis.id,
                  store.project.exportSettings.frameRate.rawValue == query.frameRate,
                  try speechContext(store: store, language: cached.context.language, mode: mode) == cached.context
            else { throw AgentCutRevisions.Conflict.clock }
        }
        let cached = speechPages.page(for: query)
        timelineActivity.resolve([.init(start: query.from, end: cached?.end ?? query.limit)])
        let (box, base) = try await Self.speechPage(analysis, query: query, cached: cached)
        try validate()
        guard var result = box.value as? [String: Any] else { throw BridgeError(message: "No speech data.") }
        var page = base
        timelineActivity.resolve([.init(start: query.from, end: page.end)])
        result["speechInput"] = mode.rawValue
        var reused = cached != nil
        if includeScreen, let media = playback?.preparedMedia?.composition {
            let jobs = SpeechScreenReview.jobs(analysis: analysis, media: media, from: query.from, to: page.end)
            let versions = AgentSpeechPages.Screens.versions(jobs)
            let evidence: [SpeechScreenReview.Result]
            if let screens = page.screens, screens.jobs == jobs, screens.files == versions {
                evidence = screens.evidence
            } else {
                reused = false
                evidence = try await SpeechScreenReview.measure(jobs)
                try validate()
                guard versions == AgentSpeechPages.Screens.versions(jobs),
                      let current = playback?.preparedMedia?.composition,
                      jobs == SpeechScreenReview.jobs(analysis: analysis, media: current, from: query.from, to: page.end)
                else { throw AgentCutRevisions.Conflict.clock }
                // Failures and missing frames can be transient. Only reuse
                // successful samples, never turn a failed read into a hit.
                if evidence.count == jobs.count && evidence.allSatisfy({ $0.changes.count == 3 }) {
                    page.screens = .init(jobs: jobs, files: versions, evidence: evidence)
                }
            }
            result["screenReview"] = evidence.map { $0.summary }
            result["screenBasis"] = "Four source-screen samples per long pause, up to eight pauses per page. Compare uncertain intervals with canvas_review, then canvas_snapshot for exact composited frames. A still screen can also show an important result."
        }
        speechPages.remember(page)
        result["reused"] = reused
        result["footage"] = AgentTimelineAccess.footage(project: store.project, durations: recordingDurations(),
                                                       from: query.from, to: page.end)
        return result
    }

    private var activeWrites = 0

    private func execute(_ method: String, _ p: [String: Any]) async throws -> Any {
        guard let store else { throw BridgeError(message: "No DogSC editor is open.") }
        // A movie request is a frozen value but some assets (notably HTML)
        // are referenced by path. Don't change them under the writer.
        let writes: Bool = switch method {
        case "project.summary", "media.list", "sticker.list", "title.list", "title.read", "template.read", "settings.get", "app.help",
             "timeline.get", "timeline.inspect", "subtitles.get", "pointer.events", "html.preview",
             "canvas.review", "canvas.snapshot", "audio.transcribe", "audio.analyzeEdits", "audio.previewCuts",
             "audio.export", "video.export", "video.exportStatus", "video.exportCancel": false
        default: true
        }
        if writes {
            guard videoExport?.exporter.isExporting != true else {
                throw BridgeError(message: "Video export in progress. Wait for completion before modifying the project or its assets.")
            }
            activeWrites += 1
        }
        defer { if writes { activeWrites -= 1 } }
        let duration = outputDuration()
        func placed(_ id: UUID) {
            timelineActivity.locateClips([id], in: store, durations: recordingDurations())
        }
        func num(_ key: String) -> Double? {
            guard let n = p[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let value = n.doubleValue
            return value.isFinite ? value : nil
        }
        if ["marker.add", "timeline.update", "timeline.remove", "title.place", "subtitles.updateText",
            "subtitles.set", "subtitles.fromWords", "subtitles.alignToSpeech"].contains(method) {
            guard store.interaction == nil else {
                throw BridgeError(message: "An edit is in progress. Wait for it to finish and read the timeline again.")
            }
            if let value = p["revision"] {
                guard let revision = value as? String, revision == (try AgentTimelineAccess.revision(store.project)) else {
                    throw BridgeError(message: "Stale or invalid revision. Nothing changed. Read the timeline again before editing.")
                }
            }
        }
        switch method {
        case "methods":
            return Self.methods.map { ["name": $0.name, "summary": $0.summary] }
        case "project.summary":
            let folders = try outputFolders(create: false).mapValues(\.path)
            let t = store.project.timeline
            let motions = Self.motionSummary(t)
            let durations = recordingDurations()
            let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: durations)
            let assets = try projectAssets()
            assets.reload()
            let usage = AgentTimelineAccess.motionUsage(motions, entries: assets.entries)
            return [
                "projectPath": projectPackageURL()?.standardizedFileURL.path ?? "",
                "workspace": workspaceURL?.path ?? "",
                "canvas": canvasSize().map { ["width": Int($0.width), "height": Int($0.height),
                                              "htmlViewport": ["width": Int(HTMLMotionRenderer.viewport(for: $0).width),
                                                               "height": Int(HTMLMotionRenderer.viewport(for: $0).height)]] as [String: Any] } ?? [:],
                "library": AssetLibrary.shared.folder.path,
                "sharedMediaFolder": AssetLibrary.sharedMediaFolder.path,
                "assetFolders": folders,
                "libraryFolders": folders, // Older external skills use this key for generated output.
                "title": store.project.title,
                "outputDuration": duration,
                "footage": AgentTimelineAccess.footage(project: store.project, durations: durations),
                "markers": AgentTimelineAccess.markerRows(store.project, map: map),
                "playhead": playback?.outputTime ?? 0,
                "editor": editorFocus(store: store, map: map),
                "animations": t.animationClips.count,
                "audioClips": t.audioClips.count,
                "stickers": t.stickerClips.count,
                "subtitles": t.subtitleCues.count,
                "media": store.projectBinAssets.count,
                "motions": motions,
                "motionUsage": usage,
            ] as [String: Any]
        case "media.list":
            let scope = p["scope"] as? String ?? "project"
            guard ["project", "shared", "library", "all"].contains(scope) else { throw BridgeError(message: "scope is project, shared, library or all.") }
            let kind = p["kind"] as? String
            var rows: [[String: Any]] = []
            if scope == "project" || scope == "all" {
                rows += store.projectBinAssets.filter { kind == nil || $0.kind.rawValue == kind }.map {
                    ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue, "path": ProjectFiles.resolve($0.path),
                     "scope": "project", "projectPath": ProjectFiles.portable(ProjectFiles.resolve($0.path)),
                     "missing": !ProjectFiles.exists($0.path)] as [String: Any]
                }
            }
            if scope == "shared" || scope == "all" {
                let shared = AssetLibrary.sharedMedia
                shared.reload()
                rows += shared.entries.filter { kind == nil || $0.kind.rawValue == kind }.map { entry in
                    var row: [String: Any] = ["id": entry.id.uuidString, "name": entry.name, "kind": entry.kind.rawValue,
                        "path": entry.path, "scope": "shared", "missing": false, "downloaded": entry.remoteSource != nil]
                    if let source = entry.remoteSource { row["sourceURL"] = source.pageURL }
                    return row
                }
            }
            if scope == "library" || scope == "all" {
                AssetLibrary.shared.reload()
                rows += AssetLibrary.shared.entries.filter { $0.favorite && (kind == nil || $0.kind.rawValue == kind) }.map {
                    ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue, "path": $0.path,
                     "scope": "library", "favorite": $0.favorite, "generated": $0.generated, "missing": !$0.exists] as [String: Any]
                }
            }
            return rows
        case "media.import":
            try AgentProjectCommands.validateTarget(p, current: projectPackageURL())
            guard let paths = p["paths"] as? [String], !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
                throw BridgeError(message: "Provide local media file paths.")
            }
            let files = paths.map(ProjectFiles.url)
            guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
                throw BridgeError(message: "One or more media paths are missing. No files imported.")
            }
            guard files.allSatisfy({ $0.pathExtension.lowercased() == "dogscproject" ||
                MediaAssetKind.kind(forExtension: $0.pathExtension) != nil || AssetLibrary.isSharedMedia($0) }) else {
                throw BridgeError(message: "Unsupported media type. No files imported.")
            }
            let imported = store.importMediaAssets(files, keepingInProject: true)
            let expected = files.filter { $0.pathExtension.lowercased() != "dogscproject" }.count
            guard imported.count == expected,
                  imported.allSatisfy({ asset in store.project.timeline.mediaAssets.contains { $0.id == asset.id } }) else {
                throw BridgeError(message: "Not all files could be imported. Check media_list before continuing.")
            }
            return imported.map { $0.id.uuidString }
        case "image.download":
            guard let raw = p["url"] as? String, let page = p["sourceURL"] as? String else {
                throw BridgeError(message: "Supply a direct image url and its sourceURL.")
            }
            let url = try RemoteSoundDownloader.remoteURL(raw)
            _ = try RemoteSoundDownloader.remoteURL(page)
            let package = ProjectFiles.package
            let local = try projectAssets()
            let library = AssetLibrary.sharedMedia
            func existing(in catalog: AssetLibrary, digest: String? = nil) -> AssetLibrary.Entry? {
                catalog.reload()
                return catalog.entries.first { entry in
                    guard entry.kind == .image, entry.exists, let source = entry.remoteSource else { return false }
                    return source.url == raw || source.sha256 == digest
                }
            }
            let entry: AssetLibrary.Entry
            if let cached = existing(in: library) { entry = cached }
            else if let projectImage = existing(in: local) {
                entry = try library.keepCopy(of: URL(fileURLWithPath: projectImage.path), kind: .image,
                                             name: projectImage.name, remote: projectImage.remoteSource)
            }
            else {
                let image = try await RemoteImageDownload.fetch(url)
                try Task.checkCancellation()
                guard self.store === store, package == ProjectFiles.package else {
                    throw BridgeError(message: "The open project changed during the download.")
                }
                if let cached = existing(in: library, digest: image.digest) { entry = cached }
                else {
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(image.suffix)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    try image.bytes.write(to: temp)
                    let label = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let base = label.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
                    entry = try library.keepCopy(of: temp, kind: .image, name: (base.isEmpty ? "Image" : base) + "." + image.suffix,
                        remote: .init(url: raw, pageURL: page, licenseURL: nil, sha256: image.digest))
                }
            }
            let asset = try store.importAssetForPlacement(entry.path)
            return ["assetId": asset.id.uuidString, "path": ProjectFiles.resolve(asset.path), "projectPath": asset.path,
                    "sharedPath": entry.path,
                    "sourceURL": entry.remoteSource?.pageURL ?? page]
        case "sound.download":
            guard let url = p["url"] as? String, let page = p["sourceURL"] as? String,
                  let license = p["licenseURL"] as? String else {
                throw BridgeError(message: "url, sourceURL and verified CC0 licenseURL are required.")
            }
            guard RemoteSoundDownloader.isCC0(license) else { throw BridgeError(message: "Only CC0 sounds are supported.") }
            _ = try RemoteSoundDownloader.remoteURL(url)
            _ = try RemoteSoundDownloader.remoteURL(page)
            let package = ProjectFiles.package
            let local = try projectAssets()
            let library = AssetLibrary.sharedMedia
            library.reload()
            let result: RemoteSoundImport.Result
            let length: Double
            if let existing = RemoteSoundImport.existing(url: url, library: library) {
                result = .init(entry: existing, reused: true)
                length = try await AVURLAsset(url: URL(fileURLWithPath: existing.path)).load(.duration).seconds
            } else if let existing = RemoteSoundImport.existing(url: url, library: local) {
                let shared = try library.keepCopy(of: URL(fileURLWithPath: existing.path), kind: .audio,
                                                  name: existing.name, remote: existing.remoteSource)
                result = .init(entry: shared, reused: true)
                length = try await AVURLAsset(url: URL(fileURLWithPath: shared.path)).load(.duration).seconds
            } else {
                let download = try await RemoteSoundDownloader.shared.download(url: url, sourceURL: page, licenseURL: license)
                defer { try? FileManager.default.removeItem(at: download.file) }
                try Task.checkCancellation()
                guard self.store === store, package == ProjectFiles.package else { throw BridgeError(message: "The project changed during the download; try again in the current project.") }
                length = download.duration
                result = try RemoteSoundImport.save(download, name: p["name"] as? String, library: library)
            }
            try Task.checkCancellation()
            guard self.store === store, package == ProjectFiles.package else { throw BridgeError(message: "The project changed during the download; try again in the current project.") }
            let owned = try local.keepCopy(of: URL(fileURLWithPath: result.entry.path), kind: .audio,
                                           name: result.entry.name, remote: result.entry.remoteSource)
            let assetID = try RemoteSoundImport.register(owned, store: store)
            return ["path": owned.path, "sharedPath": result.entry.path, "assetId": assetID.uuidString, "duration": length,
                    "reused": result.reused, "license": "CC0", "sourceURL": result.entry.remoteSource?.pageURL ?? page] as [String: Any]
        case "timeline.addAudio":
            guard let path = p["path"] as? String else { throw BridgeError(message: "path is required") }
            let asset = try store.importAssetForPlacement(path)
            let kind = AudioClipKind(rawValue: p["kind"] as? String ?? "") ?? .music
            let start = min(max(num("start") ?? 0, 0), max(duration - 0.25, 0))
            let id = try Self.insertedAudio(path: ProjectFiles.resolve(asset.path), at: start, kind: kind, in: store.project.timeline)?.id
                ?? store.addAudioClip(sourcePath: asset.path, kind: kind, at: start, outputDuration: duration)
            if num("volume") != nil || num("fadeIn") != nil || num("fadeOut") != nil {
                var timeline = store.project.timeline
                if let i = timeline.audioClips.firstIndex(where: { $0.id == id }) {
                    if let v = num("volume") { timeline.audioClips[i].volume = v }
                    if let f = num("fadeIn") { timeline.audioClips[i].fadeIn = f }
                    if let f = num("fadeOut") { timeline.audioClips[i].fadeOut = f }
                    try store.replaceTimeline(with: timeline, actionName: "AI 调整音频")
                }
            }
            placed(id)
            return id.uuidString
        case "timeline.addVideo":
            guard let path = p["path"] as? String else { throw BridgeError(message: "path is required") }
            guard AgentTimelineAccess.legacyVideoCameraFields.isDisjoint(with: p.keys) else {
                throw BridgeError(message: "Edit camera appearance on the recording or its segment.")
            }
            let appearance = try AgentTimelineAccess.VideoPlacementAppearance(parameters: p)
            let asset = try store.importAssetForPlacement(path)
            let id = try await store.addVideoClip(sourcePath: asset.path, at: num("start") ?? 0, outputDuration: duration) { clip in
                appearance.apply(to: &clip)
                if let w = num("width") { clip.width = w }
                if let x = num("x") { clip.position.x = x }
                if let y = num("y") { clip.position.y = y }
                if let v = num("volume") { clip.volume = v }
            }
            placed(id)
            return id.uuidString
        case "subtitles.get":
            let cues = store.project.timeline.subtitleCues
            if !cues.isEmpty {
                timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            }
            return cues.map { cue in
                var row: [String: Any] = ["id": cue.id.uuidString, "start": cue.timing.startTime,
                    "end": cue.timing.endTime, "text": cue.text, "secondary": cue.secondaryText ?? ""]
                row["segmentationReview"] = SubtitleText.segmentationReview(cue.text)
                return row
            }
        case "subtitles.updateText":
            guard let patches = p["cues"] as? [[String: Any]], !patches.isEmpty else {
                throw BridgeError(message: "cues is required: [{id, text?, secondary?}]. Read subtitles_get for IDs.")
            }
            var timeline = store.project.timeline
            var updated = Set<UUID>()
            for patch in patches {
                guard Set(patch.keys).isSubset(of: ["id", "text", "secondary"]),
                      let value = patch["id"] as? String, let id = UUID(uuidString: value),
                      let index = timeline.subtitleCues.firstIndex(where: { $0.id == id }),
                      updated.insert(id).inserted, patch["text"] != nil || patch["secondary"] != nil else {
                    throw BridgeError(message: "Each patch needs an existing unique subtitle id and text or secondary. Timing fields are not accepted; nothing was written.")
                }
                if let value = patch["text"] {
                    guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw BridgeError(message: "Subtitle text must be a nonempty string; nothing was written.")
                    }
                    timeline.subtitleCues[index].text = text
                }
                if let value = patch["secondary"] {
                    guard let text = value as? String else {
                        throw BridgeError(message: "secondary must be a string (empty to clear); nothing was written.")
                    }
                    timeline.subtitleCues[index].secondaryText = text.isEmpty ? nil : text
                }
            }
            timelineActivity.resolve(timeline.subtitleCues.filter { updated.contains($0.id) }
                .map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceTimeline(with: timeline, actionName: "AI 修改字幕文字")
            timelineActivity.committed(revision: store.timelineRevision)
            let review = timeline.subtitleCues.filter { updated.contains($0.id) }.compactMap { cue -> [String: String]? in
                guard let reason = SubtitleText.segmentationReview(cue.text) else { return nil }
                return ["id": cue.id.uuidString, "text": cue.text, "reason": reason]
            }
            return ["updated": updated.count, "timingUnchanged": true, "segmentationReview": review,
                    "note": "A text patch never splits a cue. Review each candidate in context and split distinct clauses at their spoken word IDs."] as [String: Any]
        case "subtitles.set":
            guard let raw = p["cues"] as? [[String: Any]] else { throw BridgeError(message: "cues is required") }
            let previous = store.project.timeline.subtitleCues
            let localStyles = Dictionary(previous.compactMap { cue in
                cue.styleOverride.map { (cue.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let cues: [SubtitleCue] = try raw.map { item in
                guard let start = (item["start"] as? NSNumber)?.doubleValue,
                      let end = (item["end"] as? NSNumber)?.doubleValue, end > start,
                      let text = item["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BridgeError(message: "Every cue needs finite start/end times and nonempty text; nothing was written.")
                }
                let id: UUID
                if let rawID = item["id"] {
                    guard let value = rawID as? String, let parsed = UUID(uuidString: value) else {
                        throw BridgeError(message: "Invalid subtitle id; nothing was written.")
                    }
                    id = parsed
                } else {
                    id = previous.first { abs($0.timing.startTime - start) < 0.000_001 && abs($0.timing.endTime - end) < 0.000_001 }?.id ?? UUID()
                }
                var cue = SubtitleCue(id: id, timing: OverlayTiming(startTime: start, duration: end - start),
                    text: text, secondaryText: (item["secondary"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                cue.styleOverride = localStyles[id]
                return cue
            }
            try Self.validateSubtitleTimes(cues, duration: duration)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "更新字幕")
            timelineActivity.committed(revision: store.timelineRevision)
            return ["count": cues.count, "note": "Supplied text and times preserved. Use subtitles_update_text for local corrections."] as [String: Any]
        case "subtitles.style":
            var timeline = store.project.timeline
            timeline.updateSubtitleStyle(ids: nil) { style in
                if let v = num("fontScale") { style.fontScale = v }
                if let v = num("bottomMargin") { style.bottomMargin = v }
                if let v = num("backgroundOpacity") { style.backgroundOpacity = v }
                if let v = p["showsSecondary"] as? Bool { style.showsSecondary = v }
            }
            try store.replaceTimeline(with: timeline, actionName: "AI 调整字幕样式")
            return ["ok": true]
        case "video.export":
            guard let videoExport else { throw BridgeError(message: "The editor's video exporter is unavailable.") }
            guard activeWrites == 0 else { throw BridgeError(message: "Wait for in-flight changes, then read the current timeline before exporting.") }
            return try videoExport.start(p, thread: currentThread, store: store, prepared: playback?.preparedMedia,
                                         wallpaper: snapshotWallpaperURL)
        case "video.exportStatus", "video.exportCancel":
            guard let videoExport else { throw BridgeError(message: "The editor's video exporter is unavailable.") }
            let call = AgentOperationLog.callID
            return try await videoExport.status(p, thread: currentThread, cancel: method == "video.exportCancel") { [weak liveProgress] percent in
                if let call { liveProgress?.measured(call, completed: percent, total: 100) }
            }
        case "audio.export":
            let turn = currentTurn
            // Bind a request to what the caller heard before it queued. A
            // pending export must not silently switch to a newer user edit.
            guard let initial = playback?.preparedMedia,
                  let mix = AgentProgramAudio.Mix(thread: currentThread, project: store.project, prepared: initial) else {
                throw BridgeError(message: "The current audio mix is not ready. Wait for media preparation before exporting.")
            }
            try await audioExports.acquire()
            defer { audioExports.release() }
            try Task.checkCancellation()
            guard self.store === store, currentTurn == turn, let prepared = playback?.preparedMedia,
                  AgentProgramAudio.Mix(thread: currentThread, project: store.project, prepared: prepared) == mix else {
                throw BridgeError(message: "The program audio changed while waiting. Nothing was written. Recheck the timeline before retrying.")
            }
            let url: URL
            if let rawPath = p["path"] as? String {
                let candidate = URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath()
                guard candidate.pathExtension.lowercased() == "m4a" else {
                    throw BridgeError(message: "audio_export path must end with .m4a.")
                }
                let allowedRoots = [workspaceURL, FileManager.default.temporaryDirectory]
                    .compactMap { $0?.standardizedFileURL.resolvingSymlinksInPath().path }
                let insideAllowed = allowedRoots.contains { root in
                    let prefix = root.hasSuffix("/") ? root : root + "/"
                    return candidate.path.hasPrefix(prefix)
                }
                guard insideAllowed else {
                    throw BridgeError(message: "audio_export path must stay inside the conversation workspace or temporary directory.")
                }
                try FileManager.default.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true)
                url = candidate
            } else {
                url = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-audio-\(UUID().uuidString).m4a")
            }
            timelineActivity.resolve([.init(start: 0, end: mix.duration)])
            let cached = programAudio.flatMap { $0.matches(mix) ? $0 : nil }
            if let cached, p["path"] == nil || url.path == cached.url.path {
                return ["path": cached.url.path, "duration": mix.duration, "reused": true] as [String: Any]
            }
            let tempOut = url.deletingLastPathComponent().appendingPathComponent(".dogsc-audio-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: tempOut) }
            let project = store.project
            let copied = try await cached?.stageCopy(to: tempOut) == true
            if !copied {
                let call = AgentOperationLog.callID
                let pipeline = try AudioOnlyExportPipeline(media: prepared.composition, outputURL: tempOut,
                    project: project, normalizesAudioLoudness: mix.normalizes) { [weak liveProgress] fraction in
                    guard let call, fraction.isFinite else { return }
                    let percent = Int(min(1, max(0, fraction)) * 100)
                    Task { @MainActor in
                        liveProgress?.measured(call, completed: percent, total: 100)
                    }
                }
                try await pipeline.run()
            }
            try Task.checkCancellation()
            guard self.store === store, currentTurn == turn, let current = playback?.preparedMedia,
                  AgentProgramAudio.Mix(thread: currentThread, project: store.project, prepared: current) == mix else {
                throw BridgeError(message: "The program audio changed during export. The requested file was not replaced. Retry on the current mix.")
            }
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempOut)
            } else {
                try FileManager.default.moveItem(at: tempOut, to: url)
            }
            programAudio = AgentProgramAudio(mix: mix, url: url)
            return ["path": url.path, "duration": mix.duration, "reused": copied] as [String: Any]
        case "template.read":
            return try MotionTemplateLibrary.read(p["path"] as? String, includeSource: p["includeSource"] as? Bool ?? false)
        case "html.create":
            let html: String
            var template: URL?
            switch (p["html"] as? String, p["templatePath"] as? String) {
            case let (page?, nil): html = page
            case let (nil, path?):
                let url = try MotionTemplateLibrary.file(path)
                guard HTMLMotion.isHTMLMotion(url.path) else { throw CocoaError(.fileReadInvalidFileName) }
                template = url
                html = try String(contentsOf: url, encoding: .utf8)
            default: throw BridgeError(message: "Supply one of html or templatePath.")
            }
            let length = max(num("duration") ?? HTMLMotion.declaredDuration(in: html) ?? 3, 0.2)
            let start = try motionStart(p, length: length, duration: duration, store: store)
            if (p["placement"] as? String) == "main", try HTMLMotion.declaredCameraSlot(in: html)?.source == .mainTrack {
                throw BridgeError(message: "A mainTrack camera slot needs the video under it. Use placement: overlay with a full-frame background.")
            }
            let file = try HTMLMotionEditing.create(name: (p["name"] as? String) ?? "", html: html,
                copy: (p["copy"] as? Bool) ?? false, template: template, timeline: store.project.timeline,
                library: try projectAssets(), allowNewLocalSounds: p["allowNewLocalSounds"] as? Bool ?? true)
            let url = file.url
            let name = (file.entry.name as NSString).deletingPathExtension
            var temporarySound: URL?
            defer { if let temporarySound { try? FileManager.default.removeItem(at: temporarySound) } }
            func requestedSound() throws -> URL? {
                if let path = p["soundPath"] as? String {
                    let local = ProjectFiles.url(path)
                    guard ProjectFiles.exists(path), MediaAssetKind.kind(forExtension: local.pathExtension) == .audio else {
                        throw BridgeError(message: "soundPath must be a downloaded or imported local audio file.")
                    }
                    return local
                } else if let raw = p["sound"], JSONSerialization.isValidJSONObject(raw) {
                    let events = try JSONDecoder().decode([SoundSynth.Event].self, from: JSONSerialization.data(withJSONObject: raw))
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-sound-\(UUID().uuidString).m4a")
                    try SoundSynth.render(events, length: length, to: temp)
                    temporarySound = temp
                    return temp
                }
                return nil
            }
            if (p["placement"] as? String) == "main" {
                let source = recordingDurations()
                guard !source.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
                if file.reused, let existing = Self.insertedSegment(motionPath: url.path, at: start, in: store.project.timeline) {
                    var actualDuration = length
                    if case let .edited(segments) = store.project.timeline.sourceSequence {
                        actualDuration = segments.first(where: { $0.id == existing })?.outputDuration ?? length
                    }
                    return ["path": url.path, "segmentId": existing.uuidString, "start": start, "duration": actualDuration,
                            "alreadyPlaced": true, "note": "This motion is already on the main track here; nothing was added."] as [String: Any]
                }
                store.importMediaAssets([url])
                let id = try await store.insertHTMLMotionOnMainTrack(
                    path: url.path, name: name, at: start, duration: length,
                    usesFrameStyle: (p["framed"] as? Bool) ?? false, sound: try requestedSound(), sourceDurations: source)
                placed(id)
                return ["path": url.path, "segmentId": id.uuidString, "start": start, "duration": length] as [String: Any]
            }
            let overlayStart = EditorStore.animationStart(start, outputDuration: duration)
            if file.reused, let existing = Self.insertedOverlay(motionPath: url.path, at: overlayStart, in: store.project.timeline) {
                return ["path": url.path, "clipId": existing.id.uuidString, "start": existing.timing.startTime,
                        "duration": existing.timing.duration, "alreadyPlaced": true, "note": "This motion is already placed here; nothing was added."] as [String: Any]
            }
            store.importMediaAssets([url])
            let id = try store.addAnimation(sourcePath: ProjectFiles.portable(url.path), at: start, outputDuration: duration,
                requestedDuration: length, position: .init(x: num("x") ?? 0.5, y: num("y") ?? 0.5), width: num("width"), sound: try requestedSound())
            guard let timing = store.project.timeline.animationClips.first(where: { $0.id == id })?.timing else {
                throw BridgeError(message: "Could not resolve the placed motion.")
            }
            placed(id)
            return ["path": url.path, "clipId": id.uuidString, "start": timing.startTime, "duration": timing.duration] as [String: Any]
        case "html.update":
            guard let html = p["html"] as? String else { throw BridgeError(message: "html is required") }
            let id: UUID?
            if let raw = p["id"] {
                guard let value = raw as? String, let parsed = UUID(uuidString: value) else {
                    throw BridgeError(message: "id must be a current clip or asset UUID.")
                }
                id = parsed
            } else { id = nil }
            let result = try HTMLMotionEditing.update(id: id, path: p["path"] as? String,
                html: html, store: store, library: try projectAssets(),
                allowNewLocalSounds: p["allowNewLocalSounds"] as? Bool ?? true)
            timelineActivity.locateClips(result.affectedClipIDs, in: store, durations: recordingDurations())
            return ["path": result.path, "assetId": result.assetID.uuidString, "unchanged": result.unchanged] as [String: Any]
        case "html.preview":
            guard let path = p["path"] as? String, let workspace = workspaceURL else { throw BridgeError(message: "path is required") }
            let resolved = ProjectFiles.resolve(path)
            let times = (p["times"] as? [NSNumber])?.map(\.doubleValue) ?? [0.3, 1, 2]
            var outputs: [String] = []
            let context = Self.previewContext
            var overrides: [String: AnimationPropertyValue] = [:]
            for (key, value) in p["params"] as? [String: Any] ?? [:] {
                if let s = value as? String { overrides[key] = s.hasPrefix("#") ? HexColor(s).map { .color($0) } ?? .string(s) : .string(s) }
                else if let n = value as? NSNumber { overrides[key] = .number(n.doubleValue) }
            }
            let canvas = canvasSize() ?? CGSize(width: 1920, height: 1080)
            let scale = min(1280 / max(canvas.width, 1), 1280 / max(canvas.height, 1), 1)
            let size = CGSize(width: (canvas.width * scale).rounded(), height: (canvas.height * scale).rounded())
            let baseName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let placements = Self.motionSummary(store.project.timeline).filter { $0["path"] as? String == resolved }
            for (index, time) in times.prefix(8).enumerated() {
                try Task.checkCancellation()
                defer {
                    if let call = AgentOperationLog.callID {
                        liveProgress?.measured(call, completed: index + 1, total: min(times.count, 8))
                    }
                }
                guard let image = await HTMLMotion.image(path: resolved, properties: overrides, time: time, pixelSize: size) else { continue }
                let imageBox = SendableCIImageBox(value: image)
                let out = workspace.appendingPathComponent("preview-\(baseName)-\(String(format: "%.2f", time)).png")
                let wrote = try await Task.detached(priority: .userInitiated) {
                    guard let cg = context.createCGImage(imageBox.value, from: CGRect(origin: .zero, size: size)),
                          let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                        return false
                    }
                    try png.write(to: out, options: .atomic)
                    return true
                }.value
                try Task.checkCancellation()
                if wrote {
                    outputs.append(out.path)
                    timelineActivity.previewMotion(at: time, placements: placements)
                }
            }
            return outputs
        case "sound.create":
            guard let raw = p["events"], JSONSerialization.isValidJSONObject(raw) else {
                throw BridgeError(message: "events is required: [{type, at, duration?, volume?, pitch?, pan?}]")
            }
            let events = try JSONDecoder().decode([SoundSynth.Event].self, from: JSONSerialization.data(withJSONObject: raw))
            let rawName = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = AssetLibrary.sanitized(rawName.isEmpty ? "音效" : rawName)
            let library = try projectAssets()
            let folder = library.folder(for: .audio)
            let original = store.project.timeline.sourceSequence
            let package = ProjectFiles.package
            let desired = folder.appendingPathComponent(name).appendingPathExtension("m4a")
            let temporary = ExportFileTransaction.makeTemporaryURL(for: desired)
            defer { try? FileManager.default.removeItem(at: temporary) }
            let length = try await Task.detached(priority: .userInitiated) {
                try SoundSynth.render(events, to: temporary)
            }.value
            try Task.checkCancellation()
            guard self.store === store, ProjectFiles.package == package,
                  p["start"] == nil || (store.interaction == nil && original.matchesStructure(of: store.project.timeline.sourceSequence))
            else { throw RecordingImportError.changed }
            // Parallel tools can pick the same name. Claim it only once the
            // writer has closed, without overwriting a previous asset.
            var url = desired
            var copy = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent(name + " " + String(copy)).appendingPathExtension("m4a")
                copy += 1
            }
            try ExportFileTransaction.promote(temporaryURL: temporary, to: url, replacing: false)
            library.addGenerated(url)
            store.importMediaAssets([url])
            var result: [String: Any] = ["path": url.path, "duration": length]
            if let start = num("start") {
                let id = try store.addAudioClip(sourcePath: ProjectFiles.portable(url.path), kind: .effect,
                                                at: start, outputDuration: duration)
                if let v = num("volume") {
                    var timeline = store.project.timeline
                    if let i = timeline.audioClips.firstIndex(where: { $0.id == id }) {
                        timeline.audioClips[i].volume = v
                        try store.replaceTimeline(with: timeline, actionName: "AI 调整音效")
                    }
                }
                placed(id)
                result["clipId"] = id.uuidString
            }
            return result
        case "timeline.insertBlack":
            let source = recordingDurations()
            guard !source.isEmpty else { throw BridgeError(message: "The project media is not ready yet.") }
            let start = min(max(num("start") ?? 0, 0), duration)
            guard let id = try await store.insertBlackOnMainTrack(at: start, duration: max(num("duration") ?? 2, 0.2), sourceDurations: source) else {
                throw BridgeError(message: "The project package is unavailable. No black clip was inserted.")
            }
            placed(id)
            return ["ok": true, "start": start, "segmentId": id.uuidString] as [String: Any]
        case "marker.add":
            let receipt = try AgentTimelineAccess.addMarker(p, to: store, durations: recordingDurations())
            timelineActivity.addedMarker(receipt, revision: store.timelineRevision)
            return receipt
        case "timeline.get":
            if (currentTurn != nil || externalCalls > 0), let call = AgentOperationLog.callID {
                timelineActivity.surveyed(call: call, revision: store.timelineRevision, duration: duration)
            }
            let description = try timelineDescription()
            if let token = description["revision"] as? String {
                cutRevisions.remember(token, project: store.project, durations: recordingDurations())
            }
            return description
        case "timeline.inspect":
            var ids: Set<UUID>?
            if let value = p["ids"] {
                guard let raw = value as? [String], raw.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                    throw BridgeError(message: "ids must be an array of timeline UUIDs.")
                }
                ids = Set(raw.compactMap(UUID.init(uuidString:)))
            }
            let durations = recordingDurations()
            let result = try AgentTimelineAccess.inspect(project: store.project, durations: durations, ids: ids)
            if let token = result["revision"] as? String {
                cutRevisions.remember(token, project: store.project, durations: durations)
            }
            if let ids { timelineActivity.locateClips(ids, in: store, durations: durations) }
            else if (currentTurn != nil || externalCalls > 0), let call = AgentOperationLog.callID {
                timelineActivity.surveyed(call: call, revision: store.timelineRevision, duration: duration)
            }
            return result
        case "timeline.update":
            guard let changes = p["changes"] as? [[String: Any]] else { throw BridgeError(message: "changes [{id,patch}] is required.") }
            let original = store.project
            let ids = Set(changes.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
            timelineActivity.locateClips(ids, in: store, durations: recordingDurations(), inspecting: true)
            var videoEnds: [String: Double] = [:]
            for change in changes {
                guard let id = (change["id"] as? String).flatMap(UUID.init(uuidString:)),
                      let clip = original.timeline.videoClips.first(where: { $0.id == id }),
                      let patch = change["patch"] as? [String: Any] else { continue }
                let path = patch["sourcePath"] as? String ?? clip.sourcePath
                if path != clip.sourcePath || (clip.sourceFileEnd == nil && !Set(patch.keys).isDisjoint(with: ["timing", "sourceStart", "playbackRate"])) {
                    if videoEnds[path] == nil { videoEnds[path] = try await OverlayVideoSource.end(of: ProjectFiles.url(path)) }
                }
            }
            guard self.store === store, store.interaction == nil, store.project == original else { throw RecordingImportError.changed }
            try Task.checkCancellation()
            let next = try AgentTimelineAccess.updated(project: original, changes: changes, durations: recordingDurations(), videoFileEnds: videoEnds)
            try store.publishTimelineEdit(next, package: projectPackageURL(), action: appLocalized("AI 编辑"))
            timelineActivity.locateClips(ids, in: store, durations: recordingDurations())
            return try AgentTimelineAccess.inspect(project: store.project, durations: recordingDurations(), ids: ids)
        case "title.list":
            return try AgentTitleTools.list(p, library: store.titleLibrary)
        case "title.read":
            return try await AgentTitleTools.read(p, library: store.titleLibrary)
        case "title.create":
            return try await AgentTitleTools.create(p, library: store.titleLibrary)
        case "title.place":
            let result = try await AgentTitleTools.place(p, store: store, duration: duration,
                durations: recordingDurations(), session: titleMediaSession)
            let ids = result.clipIDs
            timelineActivity.locateClips(Set(ids), in: store, durations: recordingDurations())
            return ["ids": ids.map(\.uuidString), "start": result.start,
                    "revision": try AgentTimelineAccess.revision(store.project)] as [String: Any]
        case "sticker.list":
            return try store.stickerShelf.catalog.toolResults(query: p["query"])
        case "timeline.addSticker":
            if p["stickerID"] != nil {
                guard store.interaction == nil, let package = projectPackageURL() else {
                    throw BridgeError(message: "Finish the active edit and open a saved project before adding stickers.")
                }
                let clip = try store.addToolSticker(p, duration: duration, package: package)
                placed(clip.id)
                return ["id": clip.id.uuidString, "value": try AgentTimelineAccess.object(clip)] as [String: Any]
            }
            guard p["color"] == nil, p["text"] == nil else {
                throw BridgeError(message: "Use stickerID from sticker_list to set a drawn sticker's color or text.")
            }
            guard let path = p["path"] as? String, let start = num("start"), let end = num("end"),
                  start.isFinite, end.isFinite, start >= 0, end > start, end <= duration,
                  MediaAssetKind.kind(forExtension: URL(fileURLWithPath: path).pathExtension) == .image,
                  FileManager.default.fileExists(atPath: ProjectFiles.resolve(path)) else {
                throw BridgeError(message: "A readable local image path and start/end within the program are required.")
            }
            let portable = try store.importAssetForPlacement(path).path
            var t = store.project.timeline
            var clip = StickerClip(timing: .init(startTime: start, duration: end - start), relativePath: portable,
                position: .init(x: num("x") ?? 0.5, y: num("y") ?? 0.5), width: num("width") ?? 0.38)
            clip.layerIndex = t.visualLayer(for: clip.timing)
            if let opacity = num("opacity") { clip.opacity = opacity }
            t.stickerClips.append(clip)
            t.organizeVisualLayers()
            try store.replaceTimeline(with: t, actionName: appLocalized("添加贴图"))
            placed(clip.id)
            return ["id": clip.id.uuidString, "value": try AgentTimelineAccess.object(clip)] as [String: Any]
        case "audio.previewCuts":
            return try await cutAnalyzedSpeech(p, preview: true)
        case "timeline.cut":
            if p["analysisId"] != nil || p["wordRanges"] != nil || p["pauses"] != nil || p["pauseGroups"] != nil || p["tightenPausesIn"] != nil {
                return try await cutAnalyzedSpeech(p)
            }
            return try await cutRanges(p["ranges"] as? [[String: Any]] ?? [], revision: p["revision"])
        case "timeline.remove":
            guard let rawIDs = p["ids"] as? [String], !rawIDs.isEmpty else {
                throw BridgeError(message: "ids must be a non-empty array of timeline UUID strings (from timeline_get).")
            }
            var parsed: [UUID] = []
            for raw in rawIDs {
                guard let id = UUID(uuidString: raw) else {
                    throw BridgeError(message: "Invalid timeline clip UUID '\(raw)'; nothing was removed.")
                }
                parsed.append(id)
            }
            timelineActivity.locateClips(Set(parsed), in: store, durations: recordingDurations(), inspecting: true)
            return try removeClips(parsed)
        case "pointer.events":
            let from = num("from"), to = num("to")
            let events = pointerEvents(from: from, to: to, kinds: p["kinds"] as? [String] ?? ["click"])
            if !events.isEmpty {
                timelineActivity.resolve([.init(start: max(0, from ?? 0), end: min(duration, to ?? duration))])
            }
            return events
        case "zoom.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let motion = store.project.motion
            let target: ZoomTarget
            if let value = p["target"] {
                guard let raw = value as? String, let selected = ZoomTarget(rawValue: raw) else {
                    throw BridgeError(message: "target must be recording or overlayVideo.")
                }
                target = selected
            } else {
                target = .recording
            }
            let transition = num("transition") ?? motion.defaultZoomTransitionDuration
            let clip = ZoomAnimationClip(
                startTime: clampedStart, endTime: clampedEnd,
                scale: min(max(num("scale") ?? motion.defaultZoomScale ?? 1.6, 1.05), 4),
                focus: NormalizedPoint(x: min(max(num("x") ?? 0.5, 0), 1), y: min(max(num("y") ?? 0.5, 0), 1)),
                easing: motion.defaultZoomEasing, enterDuration: transition, exitDuration: transition, target: target)
            try store.insertZoom(clip, actionName: "AI 添加缩放")
            placed(clip.id)
            return ["id": clip.id.uuidString, "start": clip.startTime, "end": clip.endTime]
        case "motion3d.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let lead = num("leadIn") ?? store.project.motion.defaultZoomTransitionDuration
            let target = ScreenMotionState(
                position: NormalizedPoint(x: num("x") ?? 0.5, y: num("y") ?? 0.5),
                scale: num("scale") ?? 0.9,
                rotationX: num("rotationX") ?? 0, rotationY: num("rotationY") ?? -14, rotationZ: num("rotationZ") ?? 0,
                perspective: num("perspective") ?? 0.65)
            let clip = ScreenMotionClip(
                timing: TransitionTiming(startTime: clampedStart, duration: clampedEnd - clampedStart,
                                         leadInDuration: lead, easing: store.project.motion.defaultZoomEasing,
                                         returnDuration: lead),
                target: target)
            try store.insertScreenMotion(clip, actionName: "AI 添加 3D 运镜")
            placed(clip.id)
            return ["id": clip.id.uuidString, "start": clip.timing.startTime, "end": clip.timing.endTime]
        case "highlight.add":
            guard let rawStart = num("start"), let rawEnd = num("end") else {
                throw BridgeError(message: "start and end (output seconds, end > start) are required.")
            }
            let clampedStart = max(rawStart, 0), clampedEnd = min(rawEnd, duration)
            guard clampedEnd > clampedStart else {
                throw BridgeError(message: "start and end must overlap the program with end > start.")
            }
            let style: MosaicEffectStyle = (p["style"] as? String) == "blur" ? .blur : .spotlight
            var clip = MosaicClip(
                timing: OverlayTiming(startTime: clampedStart, duration: clampedEnd - clampedStart),
                sourceRect: NormalizedOverlayRect(x: num("x") ?? 0.35, y: num("y") ?? 0.39,
                                                  width: num("width") ?? 0.3, height: num("height") ?? 0.22).clamped(),
                style: style,
                transitionStyle: .smooth)
            if let dim = num("dim") { clip.spotlightDimming = min(max(dim, 0), 0.9) }
            var timeline = store.project.timeline
            timeline.mosaicClips.append(clip)
            try store.replaceTimeline(with: timeline, actionName: style == .blur ? "AI 添加柔化" : "AI 添加聚光")
            placed(clip.id)
            return ["id": clip.id.uuidString]
        case "settings.get":
            return try settingsJSON()
        case "settings.set":
            guard let patch = p["patch"] as? [String: Any] else { throw BridgeError(message: "patch (object) is required.") }
            return try applySettings(patch)
        case "app.help":
            return Self.appHelp(topic: p["topic"] as? String)
        case "canvas.snapshot":
            return try await canvasSnapshot(p)
        case "canvas.review":
            return try await canvasReview(p)
        case "audio.transcribe":
            let mode = try SpeechInputMode.parse(p["speechInput"])
            let analysis = try await analyzeSpeech(p, mode: mode)
            var page = try analysis.captionPage(fromWord: p["fromWord"], frameRate: store.project.exportSettings.frameRate.rawValue)
            if let rows = page["words"] as? [[String: Any]], let first = rows.first?["i"] as? Int,
               let last = rows.last?["i"] as? Int {
                timelineActivity.resolve([.init(start: analysis.transcript.words[first].start,
                    end: min(analysis.duration, analysis.transcript.words[last].end))])
            }
            page["speechInput"] = mode.rawValue
            return page
        case "audio.analyzeEdits":
            let mode = try SpeechInputMode.parse(p["speechInput"])
            let previousID = speechAnalysis?.analysis.id
            let analysis = try await analyzeSpeech(p, mode: mode)
            let from = num("from") ?? 0
            let requestedEnd = num("to") ?? min(from + 180, analysis.duration)
            guard from.isFinite, requestedEnd.isFinite, from >= 0, from < analysis.duration, requestedEnd > from else {
                throw BridgeError(message: "from/to must be a positive output-time window within the program.")
            }
            let review = p["speechReview"] as? Bool ?? false
            let limit = min(requestedEnd, from + (review ? 90 : 300), analysis.duration)
            let query = AgentSpeechPages.Query(analysis: analysis.id, from: from, limit: limit,
                frameRate: store.project.exportSettings.frameRate.rawValue, review: review,
                words: p["includeWords"] as? Bool ?? false, waveform: p["includeWaveform"] as? Bool ?? false)
            var page = try await reviewSpeech(analysis, mode: mode, store: store, query: query,
                                              includeScreen: p["includeVisualActivity"] as? Bool ?? review)
            // A new review window may still be based on an existing recognition.
            page["analysisReused"] = previousID == analysis.id
            return page
        case "subtitles.fromWords":
            guard let transcript = lastTranscript, !transcript.words.isEmpty else {
                throw BridgeError(message: "Call audio_transcribe first: lines are timed from its words.")
            }
            guard let cached = speechAnalysis,
                  transcriptSequence?.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles,
                  try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context,
                  p["analysisId"] == nil || p["analysisId"] as? String == cached.analysis.id else {
                throw BridgeError(message: "The transcript does not match the current audio. Transcribe the current program before using word IDs.")
            }
            let words = transcript.words
            guard let raw = p["cues"] as? [[String: Any]], !raw.isEmpty else {
                throw BridgeError(message: "cues is required: [{from,to,secondary?}]. The transcript supplies the text by default.")
            }
            var lines: [WordLine] = []
            var previousTo = -1
            for (index, item) in raw.enumerated() {
                guard let fromNumber = item["from"] as? NSNumber, let toNumber = item["to"] as? NSNumber,
                      fromNumber.doubleValue.isFinite, toNumber.doubleValue.isFinite,
                      fromNumber.doubleValue >= 0, fromNumber.doubleValue <= toNumber.doubleValue,
                      toNumber.doubleValue < Double(words.count),
                      fromNumber.doubleValue.rounded() == fromNumber.doubleValue,
                      toNumber.doubleValue.rounded() == toNumber.doubleValue else {
                    throw BridgeError(message: "cue \(index): invalid word indexes; nothing was written.")
                }
                let text = item["text"] as? String
                if item["text"] != nil, text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    throw BridgeError(message: "cue \(index): omit text for transcript wording or provide a nonempty string.")
                }
                let from = fromNumber.intValue, to = toNumber.intValue
                guard from > previousTo, to >= from else {
                    throw BridgeError(message: "cue \(index): word range \(from)-\(to) overlaps or is out of order; nothing was written.")
                }
                for key in ["start", "end"] where item[key] != nil && !(item[key] is NSNumber) {
                    throw BridgeError(message: "cue \(index): \(key) must be an output time in seconds.")
                }
                for key in ["holdToNext", "keepInterjection"] {
                    if let flag = item[key], !(flag is Bool) {
                        throw BridgeError(message: "cue \(index): \(key) must be a boolean.")
                    }
                }
                lines.append(WordLine(from: from, to: to, text: text,
                    secondary: (item["secondary"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    start: (item["start"] as? NSNumber)?.doubleValue,
                    end: (item["end"] as? NSNumber)?.doubleValue,
                    holdToNext: item["holdToNext"] as? Bool,
                    keepInterjection: item["keepInterjection"] as? Bool ?? false))
                previousTo = to
            }
            let alignment = cached.analysis.subtitleAlignment
            lines = try Self.splitAtSpeechPauses(lines, alignment: alignment)
            let timedCues = Self.timed(lines, words: words, alignment: alignment, programDuration: duration)
            let cues = timedCues.filter { !$0.text.isEmpty }
            try Self.validateSubtitleTimes(cues, duration: duration)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "AI 生成字幕")
            timelineActivity.committed(revision: store.timelineRevision)
            let covered = Set(lines.flatMap { Array($0.from...$0.to) })
            let uncovered = words.indices.filter { !covered.contains($0) && SpeechEditAnalysis.isSpoken(alignment.captionWording[$0]) }
            let uncertain = Set(alignment.unresolvedWords + alignment.lowEnergyWords)
            let onsetReview = zip(lines, timedCues).compactMap { line, cue -> [String: Any]? in
                guard !cue.text.isEmpty,
                      let first = (line.from...line.to).first(where: { SpeechEditAnalysis.isSpoken(alignment.captionWording[$0]) }),
                      uncertain.contains(first) else { return nil }
                return ["id": cue.id.uuidString, "firstWord": first, "text": cue.text,
                        "start": cue.timing.startTime, "recognizerEnd": words[first].end]
            }
            let frameRate = store.project.exportSettings.frameRate.rawValue
            let gaps = cues.indices.dropFirst().compactMap { i -> [String: Any]? in
                let previous = cues[i - 1], next = cues[i]
                let gap = next.timing.startTime - previous.timing.endTime
                guard gap > 0.000_01 else { return nil }
                return ["previousId": previous.id.uuidString, "nextId": next.id.uuidString,
                    "start": previous.timing.endTime, "end": next.timing.startTime,
                    "duration": gap, "durationFrames": gap * Double(frameRate)]
            }
            let review = zip(lines, timedCues).compactMap { line, cue -> [String: Any]? in
                guard let reason = SubtitleText.segmentationReview(cue.text) else { return nil }
                return ["id": cue.id.uuidString, "from": line.from, "to": line.to, "text": cue.text, "reason": reason]
            }
            return ["count": cues.count, "analysisId": cached.analysis.id, "segmentationReview": review, "onsetReview": onsetReview,
                    "omittedEmptyCues": timedCues.count - cues.count,
                    "uncoveredWords": uncovered, "alignment": alignment.description(raw: words),
                    "videoFrameRate": frameRate, "gaps": gaps,
                    "cueTimes": cues.map { ["id": $0.id.uuidString, "start": $0.timing.startTime, "end": $0.timing.endTime, "text": $0.text] as [String: Any] },
                    "note": "Short lines receive reading time before remaining gaps up to 0.20 s are bridged. Explicit end or holdToNext=false disables automatic extension. Starts and audio are unchanged."] as [String: Any]

        case "subtitles.alignToSpeech":
            guard let prepared = playback?.preparedMedia,
                  prepared.request.sourceSequence.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles else {
                throw BridgeError(message: "Audio for the current cut is still preparing; try again once it is ready.")
            }
            let original = store.project
            let originalCues = original.timeline.subtitleCues
            let mode = try SpeechInputMode.parse(p["speechInput"])
            timelineActivity.resolve(originalCues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            let speech: SpeechActivity
            if let cached = speechAnalysis, cached.context.mode == mode,
               (try? speechContext(store: store, language: cached.context.language, mode: mode)) == cached.context {
                speech = cached.analysis.acoustics.activity
            } else {
                let input = SpeechAnalysisInput(media: prepared.composition, project: original, mode: mode)
                let pcm = try await input.render()
                defer { withExtendedLifetime(pcm) {} }
                speech = try await Task.detached(priority: .userInitiated) { try SpeechActivity.measure(url: pcm.url) }.value
            }
            guard self.store === store, store.interaction == nil, store.project == original else {
                throw BridgeError(message: "The project or captions changed during speech analysis; nothing was written.")
            }
            let cues = Self.settled(originalCues, speech: speech)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "字幕对齐语音")
            timelineActivity.committed(revision: store.timelineRevision)
            return ["count": cues.count] as [String: Any]
        default:
            throw BridgeError(message: "Unknown method \(method). Call 'methods' for the list.")
        }
    }
}
