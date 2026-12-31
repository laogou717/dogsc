import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

@MainActor
final class AgentBridgeServer {
    static let shared = AgentBridgeServer()

    static let previewContext = CIContext(options: [.cacheIntermediates: false])

    struct BridgeTransportState {
        var activeConnections = 0
    }

    struct SendableJSONBox: @unchecked Sendable {
        let value: Any
    }

    struct SendableParamsBox: @unchecked Sendable {
        let value: [String: Any]
    }

    struct SendableCIImageBox: @unchecked Sendable {
        let value: CIImage
    }
    weak var store: EditorStore?

    typealias SpeechAnalyzer = @MainActor (SpeechAnalysisInput, String) async throws
        -> (analysis: SpeechEditAnalysis, renderMS: Double, recognitionAndEvidenceMS: Double)
    let speechAnalyzer: SpeechAnalyzer

    init(store: EditorStore? = nil, playback: EditorPlaybackController? = nil,
         speechAnalyzer: @escaping SpeechAnalyzer = { try await $0.analyze(language: $1) }) {
        self.store = store
        self.playback = playback
        self.speechAnalyzer = speechAnalyzer
        if let store {
            previewDuration = store.outputDuration
            recordingDurations = store.recordingDurations
        }
        if let playback {
            recordingDurations = { [weak playback] in playback?.preparedMedia?.plan.timelineMap.sourceDurations ?? [:] }
        }
    }

    var playback: EditorPlaybackController?
    var previewDuration: () -> TimeInterval = { 0 }
    var recordingDurations: () -> [UUID: TimeInterval] = { [:] }

    func outputDuration() -> TimeInterval {
        let sources = recordingDurations()
        guard let store, !sources.isEmpty,
              let map = try? TimelineMap(sourceSequence: store.project.timeline.sourceSequence,
                                         sourceDurations: sources) else { return previewDuration() }
        return map.outputDuration
    }
    var pointerEventsBySource: () -> [UUID: [PointerEventRecord]] = { [:] }
    var canvasSize: () -> CGSize? = { nil }
    var snapshotWallpaperURL: (BackgroundSource) -> URL? = { _ in nil }
    var activityHandler: ((String) -> Void)?
    var stepHandler: ((AgentChatModel.Step) -> Void)?
    weak var liveProgress: AgentTurnProgress?
    struct TurnSnapshot {
        let before: RecorderProject
        let after: RecorderProject
    }
    var turnSnapshots: [UUID: TurnSnapshot] = [:]
    var turnSnapshotOrder: [UUID] = []
    static let maxTurnSnapshots = 20
    var turnStart: RecorderProject?
    var currentTurn: UUID?
    var currentThread: String?
    var programAudio: AgentProgramAudio?
    var speechPages = AgentSpeechPages()
    var speechThread: String?
    var cutRevisions = AgentCutRevisions()
    let detachedActivity = AgentTimelineActivity()
    let motionPatterns = AgentMotionPatterns()
    let motionReview = AgentMotionReview()
    var timelineActivity: AgentTimelineActivity { store?.agentTimelineActivity ?? detachedActivity }
    var turnTiming: AgentTurnTiming?

    func dispatchedPrompt(_ prompt: String, system: String = "", reused: Bool = false) {
        turnTiming?.dispatch(inputBytes: prompt.utf8.count + system.utf8.count, reused: reused)
    }

    func receivedCLIEvent(turn: UUID?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let turn, turn == currentTurn else { return }
        turnTiming?.received(at: time)
    }
    var lastTranscript: SystemTranscriber.Transcript?
    var transcriptSequence: SourceSequence?
    struct SpeechContext: Equatable, Sendable {
        let sequence: SourceSequence
        let inputs: [EditorMediaInput]
        let manifests: [UUID: ProjectMediaManifest]
        let audio: AudioStyle
        let overrides: [UUID: PrimarySegmentAudioOverrides]
        let recordingAudioEdits: [AudioClip]
        let language: String
        let mode: SpeechInputMode
    }
    final class PendingSpeechAnalysis {
        let id = UUID()
        let context: SpeechContext
        let task: Task<SpeechEditAnalysis, Error>
        var waiters = Set<UUID>()
        var shortcutTurn: UUID?
        init(context: SpeechContext, task: Task<SpeechEditAnalysis, Error>) {
            self.context = context
            self.task = task
        }
    }
    var speechAnalysis: (context: SpeechContext, analysis: SpeechEditAnalysis)?
    var pendingSpeechAnalysis: PendingSpeechAnalysis?
    var shortcutPreparation: Task<Void, Never>?
    var projectPackageURL: () -> URL? = { nil }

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

    func outputFolders(create: Bool) throws -> [String: URL] {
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

    var existingAssetIDs = Set<UUID>()

    func projectAssets() throws -> AssetLibrary {
        guard let package = projectPackageURL() else { throw BridgeError(message: "No project package is open.") }
        return AssetLibrary.projectAssets(in: package)
    }

    func beginUndoBatch(turn: UUID? = nil, thread: String? = nil) {
        cancelShortcutPreparation()
        timelineActivity.cancelAll()
        turnTiming = turn == nil ? nil : AgentTurnTiming()
        if let assets = try? projectAssets() {
            assets.reload()
            existingAssetIDs = Set(assets.entries.map(\.id))
        }
        currentTurn = turn
        currentThread = thread
        turnStart = store?.project
        store?.beginAgentUndoBatch(actionName: appLocalized("AI 编辑"))
    }

    @discardableResult
    func endUndoBatch() -> [AgentChatModel.Change] {
        cancelShortcutPreparation()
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

    static func span(_ start: Double, _ end: Double) -> String { clock(start) + "–" + clock(end) }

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

    let channel = Channel(scope: .editor)
    var endpoint: AgentBridgeEndpoint? { channel.endpoint }
    var hasActiveRequests: Bool { !running.isEmpty }
    func isPrepared(for session: UUID) -> Bool {
        endpoint != nil && playback?.preparedMedia?.request.editorSessionID.rawValue == session
    }

    var isHeadlessMode = false
    var headlessEndpointOutURL: URL?
    var headlessSaveHandler: (@MainActor () throws -> String)?
    var headlessAutoZoomHandler: (@MainActor ([String: Any]) async throws -> [String: Any])?
    var headlessExportHandler: (@MainActor ([String: Any]) async throws -> [String: Any])?
    var headlessShutdownHandler: (@MainActor () -> Void)?
    var onBridgeReady: (@MainActor (AgentBridgeEndpoint) -> Void)?

    func attach(store: EditorStore, playback: EditorPlaybackController, outputDuration: @escaping () -> TimeInterval,
                recordingDurations: @escaping () -> [UUID: TimeInterval] = { [:] }, canvasSize: @escaping () -> CGSize? = { nil }) {
        if self.store !== store {
            cancelShortcutPreparation()
            if self.store != nil { AgentChatModel.shared.closeProjectConversation() }
            stopBridge()
            turnSnapshots.removeAll()
            turnSnapshotOrder.removeAll()
            cutRevisions = AgentCutRevisions()
            programAudio = nil
            speechPages = AgentSpeechPages()
            speechThread = nil
            lastTranscript = nil; transcriptSequence = nil
            speechAnalysis = nil
            pendingSpeechAnalysis?.task.cancel(); pendingSpeechAnalysis = nil
        }
        self.store = store
        self.playback = playback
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
        speechPages = AgentSpeechPages()
        speechThread = nil
        previewDuration = { 0 }
        recordingDurations = { [:] }
        pointerEventsBySource = { [:] }
        canvasSize = { nil }
        snapshotWallpaperURL = { _ in nil }
        stopBridge()
        self.store = nil
        lastTranscript = nil; transcriptSequence = nil
        speechAnalysis = nil
        pendingSpeechAnalysis?.task.cancel(); pendingSpeechAnalysis = nil
        playback = nil
    }

    struct BridgeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let methods: [(name: String, summary: String)] = AgentToolCatalog.bridgeMethodSummaries

    func perform(_ method: String, _ params: [String: Any]) async throws -> Any {
        try await call(method, params)
    }

    func call(_ method: String, _ p: [String: Any]) async throws -> Any {
        final class Box: @unchecked Sendable { let value: Any; init(_ v: Any) { value = v } }
        nonisolated(unsafe) let params = p
        let id = UUID()
        let turn = currentTurn
        let startedAt = ProcessInfo.processInfo.systemUptime
        if let turn {
            turnTiming?.begin(id, at: startedAt)
            let name = (method == "html.create" || method == "sound.create") ? p["name"] as? String : nil
            liveProgress?.begin(id, method: method, detail: name)
            if (method != "timeline.inspect" || (p["ids"] as? [String])?.isEmpty == false),
               (method != "sound.create" || p["start"] != nil) {
                timelineActivity.begin(turn: turn, call: id, method: method, duration: outputDuration(),
                                       revision: store?.timelineRevision ?? 0)
            }
        }
        var terminal = AgentTimelineWork.Phase.failed
        defer {
            if let turn, turn == currentTurn {
                turnTiming?.end(id, hasEdits: store?.agentBatchHasEdits == true)
                timelineActivity.finish(id, phase: terminal)
                liveProgress?.end(id)
            }
        }
        recordDiagnostics("tool.started", turn: turn, fields: [
            "callId": id.uuidString, "method": method, "parameters": p,
        ])
        let task = Task { @MainActor in
            try await AgentOperationLog.$callID.withValue(id) {
                try await EditorStore.$isAgentMutation.withValue(true) {
                    try Task.checkCancellation()
                    let result = try await self.execute(method, params)
                    guard method == "project.summary" || method == "html.create" || method == "html.update",
                          var response = result as? [String: Any], let store = self.store else {
                        return Box(result)
                    }
                    let motions = response["motions"] as? [[String: Any]] ?? Self.motionSummary(store.project.timeline)
                    let placements = motions.compactMap(AgentMotionPatterns.Placement.init)
                    let viewport = self.canvasSize().map { HTMLMotionRenderer.viewport(for: $0) }
                        ?? CGSize(width: 1920, height: 1080)
                    let path = response["path"] as? String
                    if (path != nil && p["html"] != nil) || (method == "project.summary" && p["reviewMotions"] as? Bool == true) {
                        response["motionReview"] = await self.motionReview.report(for: motions, in: store.project.timeline,
                            viewport: viewport, path: path, instance: (response["clipId"] ?? response["segmentId"]) as? String)
                    }
                    let joins = AgentMotionPatterns.joins(placements, involving: path)
                    if !joins.isEmpty { response["motionJoins"] = joins }
                    if let path {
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
            let result = try await task.value.value
            guard !task.isCancelled else { throw CancellationError() }
            terminal = .succeeded
            recordDiagnostics("tool.finished", turn: turn, fields: [
                "callId": id.uuidString, "method": method, "status": "succeeded",
                "durationMS": (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000,
                "result": result,
            ])
            if turn == currentTurn { report(method, p, result, call: id) }
            return result
        } catch {
            if task.isCancelled || error is CancellationError {
                terminal = .cancelled
            } else if let turn, turn == currentTurn, let stepHandler {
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

    var running: [UUID: () -> Void] = [:]

    func cancelRunning() {
        cancelShortcutPreparation()
        timelineActivity.cancelAll()
        running.values.forEach { $0() }
        running = [:]
    }

    nonisolated static func speechPage(_ analysis: SpeechEditAnalysis, query: AgentSpeechPages.Query,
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

    func execute(_ method: String, _ p: [String: Any]) async throws -> Any {
        guard let store else { throw BridgeError(message: "No DogSC editor is open.") }
        let duration = outputDuration()
        func placed(_ id: UUID) {
            timelineActivity.locateClips([id], in: store, durations: recordingDurations())
        }
        func num(_ key: String) -> Double? {
            guard let n = p[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let value = n.doubleValue
            return value.isFinite ? value : nil
        }
        if ["marker.add", "timeline.update", "timeline.remove", "subtitles.updateText",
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
        if let result = try await handleProjectAndMedia(method, p, store: store, duration: duration, placed: placed, num: num) {
            return result
        }
        if let result = try await handleTimelineAndMotion(method, p, store: store, duration: duration, placed: placed, num: num) {
            return result
        }
        if let result = try await handleSpeechAndSubtitles(method, p, store: store, duration: duration, placed: placed, num: num) {
            return result
        }
        if let result = try await handleHeadless(method, p, store: store, duration: duration, placed: placed, num: num) {
            return result
        }
        throw BridgeError(message: "Unknown method \(method). Call 'methods' for the list.")
    }
}
