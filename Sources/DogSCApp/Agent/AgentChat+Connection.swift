import AppKit
import DogSCAgentProtocol
import Foundation

@MainActor

extension AgentChatModel {
    func connect(_ candidate: Provider) {
        guard isAvailable(candidate) else { return }
        let previous = provider ?? lastDisconnectedProvider
        if candidate != .gemini { closeIdleAntigravitySession() }
        provider = candidate
        lastDisconnectedProvider = nil
        UserDefaults.standard.set(candidate.rawValue, forKey: "agent.provider")
        if candidate == .codex, codexModels.isEmpty { loadCodexModels() }
        if candidate == .claude, claudeAccount != .signedIn { refreshClaudeAccount() }
        if candidate == .gemini, (otherAccount[Provider.gemini.rawValue] != .signedIn || antigravityModels.isEmpty) {
            refreshAntigravityAccount()
        }
        recordProviderSwitchIfNeeded(from: previous, to: candidate)
    }

    var switchableProviders: [Provider] {
        Provider.allCases.filter { isAvailable($0) }
    }

    func switchProvider(to candidate: Provider) {
        guard candidate != provider, !isRunning else { return }
        connect(candidate)
    }

    func recordProviderSwitchIfNeeded(from previous: Provider?, to candidate: Provider) {
        guard provider == candidate, !messages.isEmpty else { return }
        let hadTrailingSwitch = messages.last.map(Self.isProviderSwitchNotice) ?? false
        guard (previous != nil && previous != candidate) || hadTrailingSwitch else { return }
        let notice = String(format: appLocalized("已切换到 %@，接着这段对话继续"), candidate.title)
        messages = Self.updatingTrailingProviderSwitch(in: messages, notice: notice)
    }

    static func isProviderSwitchNotice(_ message: Message) -> Bool {
        message.role == .activity
            && (message.isProviderSwitch == true || message.text.hasPrefix(appLocalized("已切换到")))
    }

    static func updatingTrailingProviderSwitch(in list: [Message], notice: String) -> [Message] {
        var result = list
        var tailStart = result.count
        while tailStart > 0, isProviderSwitchNotice(result[tailStart - 1]) {
            tailStart -= 1
        }
        if tailStart < result.count {
            if result.count - tailStart > 1 {
                result.removeSubrange((tailStart + 1)..<result.count)
            }
            result[tailStart].text = notice
            result[tailStart].isProviderSwitch = true
        } else {
            result.append(Message(role: .activity, text: notice, isProviderSwitch: true))
        }
        return result
    }

    func continueElsewhere(_ candidate: Provider, from messageID: UUID) {
        guard !isRunning else { return }
        dismiss(messageID)
        switchProvider(to: candidate)
        guard let last = messages.last(where: { $0.role == .user }) else { return }
        pendingAttachments = last.attachments ?? []
        send(last.text)
    }

    func disconnect() {
        stop()
        closeIdleAntigravitySession()
        if let current = provider { lastDisconnectedProvider = current }
        provider = nil
        UserDefaults.standard.removeObject(forKey: "agent.provider")
    }

    func loadConversation() {
        guard let workspace = AgentBridgeServer.shared.conversationRootURL,
              conversationWorkspace != workspace else { return }
        conversationWorkspace = workspace
        threads = []
        let latest = conversationPersistence.latest(in: workspace)
        open(latest.url, messages: latest.messages)
        refreshThreads()
    }

    func closeProjectConversation() {
        queued = []
        interruptRequested = false
        if isRunning {
            stop()
            if isRunning { finish(reply: nil, turn: turnID, collectMedia: false) }
        }
        closeIdleAntigravitySession()
        conversationPersistence.flush()
        historyRevision &+= 1
        conversationWorkspace = nil
        conversationURL = nil
        streamingMessageID = nil
        messages = []
        threads = []
        queued = []
        pendingAttachments = []
    }

    func threadURL(_ id: String, in workspace: URL) -> URL {
        id == "conversation" ? workspace.appendingPathComponent("conversation.json")
            : workspace.appendingPathComponent("conversations", isDirectory: true).appendingPathComponent("\(id).json")
    }

    func open(_ url: URL, messages list: [Message]) {
        closeIdleAntigravitySession()
        conversationURL = nil
        streamingMessageID = nil
        pendingAttachments = []
        queued = []
        messages = Self.groupingLegacyActivity(list)
        conversationURL = url
    }

    static func groupingLegacyActivity(_ list: [Message]) -> [Message] {
        var out: [Message] = []
        for message in list {
            if isProviderSwitchNotice(message) {
                var normalized = message
                normalized.isProviderSwitch = true
                if let last = out.indices.last, isProviderSwitchNotice(out[last]) {
                    out[last].text = normalized.text
                    out[last].isProviderSwitch = true
                } else {
                    out.append(normalized)
                }
                continue
            }
            guard message.role == .activity else { out.append(message); continue }
            let step = Step(title: message.text)
            if let last = out.indices.last, out[last].role == .steps {
                out[last].steps = (out[last].steps ?? []) + [step]
            } else {
                out.append(Message(role: .steps, text: "", steps: [step]))
            }
        }
        return out
    }

    var currentThreadID: String? { conversationURL?.deletingPathExtension().lastPathComponent }

    var fileLinkBase: URL? {
        guard let conversationWorkspace, let currentThreadID else { return nil }
        return AgentBridgeServer.workspace(for: currentThreadID, in: conversationWorkspace)
    }

    struct TranscriptID: Hashable {
        let conversation: URL?
        let firstMessage: UUID?
    }

    var transcriptID: TranscriptID {
        TranscriptID(conversation: conversationURL, firstMessage: messages.first?.id)
    }

    var threadTitle: String {
        messages.first(where: { $0.role == .user })?.text ?? appLocalized("新对话")
    }

    func refreshThreads() {
        historyRevision &+= 1
        let revision = historyRevision
        guard let workspace = AgentBridgeServer.shared.conversationRootURL else { threads = []; return }
        conversationPersistence.summaries(in: workspace) { [weak self] result in
            EditorMainRunLoop.perform { [weak self] in
                guard let self, self.historyRevision == revision,
                      AgentBridgeServer.shared.conversationRootURL == workspace else { return }
                self.threads = result
            }
        }
    }

    func openThread(_ id: String) {
        guard !isRunning, let workspace = AgentBridgeServer.shared.conversationRootURL else { return }
        let url = threadURL(id, in: workspace)
        guard currentThreadID != id else { return }
        conversationPersistence.flush()
        guard let list = conversationPersistence.messages(at: url) else { refreshThreads(); return }
        open(url, messages: list)
    }

    func newThread() {
        guard !isRunning, let workspace = AgentBridgeServer.shared.conversationRootURL else { return }
        conversationPersistence.flush()
        open(AgentConversationPersistence.newThreadURL(in: workspace), messages: [])
        refreshThreads()
    }

    func deleteThread(_ id: String) {
        guard !isRunning, let workspace = AgentBridgeServer.shared.conversationRootURL else { return }
        AntigravityCheckpoint.save(nil, thread: id, workspace: AgentBridgeServer.workspace(for: id, in: workspace))
        let url = threadURL(id, in: workspace)
        let isCurrent = currentThreadID == id
        conversationPersistence.remove(url)
        if isCurrent { newThread() } else { refreshThreads() }
    }

    func saveConversationIfDue() {
        guard streamingMessageID != nil else {
            hasUnsavedStreamingEdits = false
            saveConversation()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastStreamingSaveAt >= 2.5 {
            lastStreamingSaveAt = now
            hasUnsavedStreamingEdits = false
            saveConversation()
        } else {
            hasUnsavedStreamingEdits = true
        }
    }

    func saveConversation() {
        guard let conversationURL, !messages.isEmpty else { return }
        hasUnsavedStreamingEdits = false
        conversationPersistence.save(messages, to: conversationURL)
    }

    func dismiss(_ id: UUID) {
        messages.removeAll { $0.id == id }
    }

    func clear() {
        stop()
        if isRunning { finish(reply: nil, turn: turnID, collectMedia: false) }
        closeIdleAntigravitySession()
        if let thread = currentThreadID, let workspace = AgentBridgeServer.shared.workspaceURL {
            AntigravityCheckpoint.save(nil, thread: thread, workspace: workspace)
        }
        if let url = conversationURL {
            conversationPersistence.remove(url)
        }
        streamingMessageID = nil
        messages.removeAll()
        refreshThreads()
    }

    func modelUse(_ model: CodexModel) -> String {
        if provider == .claude || provider == .gemini { return model.summary }
        let text = (model.summary + " " + model.slug).lowercased()
        let older = Self.isOlder(model)
        let use: String
        if text.contains("frontier") || text.contains("most demanding") || text.contains("most capable") {
            use = appLocalized("最强，适合复杂的多步修改和创作")
        } else if text.contains("fast") || text.contains("efficient") || text.contains("affordable") || text.contains("mini") || text.contains("nano") {
            use = appLocalized("更快，适合改字幕、调参数")
        } else if text.contains("codex") {
            use = appLocalized("擅长生成动画和脚本")
        } else if text.contains("balanced") || text.contains("straightforward") {
            use = appLocalized("均衡，适合常规修改")
        } else {
            use = appLocalized("主力模型，日常修改的首选")
        }
        return older ? appLocalized("旧版") + " · " + use : use
    }

    static func isOlder(_ model: CodexModel) -> Bool {
        let summary = model.summary.lowercased()
        return summary.contains("older") || summary.contains("previous")
    }

    static func effortHint(_ effort: String) -> String {
        switch effort {
        case "minimal", "low": appLocalized("最快，适合简单的修改。")
        case "medium": appLocalized("日常修改用“中”就够了。")
        case "high": appLocalized("更仔细，适合多步修改，会慢一些。")
        default: appLocalized("最仔细，适合复杂的创作，会明显更慢。")
        }
    }

    var projectContext: [String] { AgentBridgeServer.shared.contextLabels() }

    static var installInstructions: String {
        let mcp = AgentIntegrations.mcpLauncher.path
        let skillDir = AgentIntegrations.stableSkillFolder.path
        return """
        请帮我配置 DogSC（丝滑录屏）的 MCP，方便我从这里启动应用、新建或打开项目、导入素材和剪辑。
        1. 添加用户级 stdio MCP 服务器 "dogsc"，命令：\(String(reflecting: mcp))（无参数，超时建议 900 秒）。
        2. 如支持 Agent Skills，请将 \(String(reflecting: skillDir)) 目录同步到你的技能目录（名称 dogsc-editor）；不支持可跳过，MCP 连接会自动提供核心指南。
        3. 配置完成后调用 dogsc 的 app_status 验证连接，应用未运行时也可检查，无需新建测试项目。
        """
    }

    func send(_ text: String, includePendingAttachments: Bool = true, prepareSpeech: Bool = false) {
        var request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = includePendingAttachments ? pendingAttachments : []
        guard !isStopping, !request.isEmpty || !attachments.isEmpty, let provider else { return }
        if request.isEmpty { request = appLocalized("参考附件") }
        if includePendingAttachments { pendingAttachments = [] }
        if isRunning {
            queued.append(QueuedMessage(text: request, attachments: attachments, prepareSpeech: prepareSpeech))
            return
        }
        startTurn(request, attachments: attachments, provider: provider, prepareSpeech: prepareSpeech)
    }

    static func promptHistory(_ source: ArraySlice<Message>) -> [Message] {
        let recent = source.reversed().lazy.compactMap { message -> Message? in
            switch message.role {
            case .user:
                var text = message.text
                if let atts = message.attachments, !atts.isEmpty {
                    let names = atts.map(\.name).joined(separator: ", ")
                    text += " [Attachments: \(names)]"
                }
                return Message(role: .user, text: text)
            case .assistant:
                return message
            case .steps:
                var summaries: [String] = [], completed: [String] = []
                func finishRun() {
                    guard !completed.isEmpty else { return }
                    summaries.append("[Done in DogSC: \(completed.joined(separator: " · "))]")
                    completed.removeAll(keepingCapacity: true)
                }
                for group in AgentStepGroup.collect(message.steps ?? []) {
                    guard let step = group.steps.first else { continue }
                    if step.done {
                        completed.append(group.isRepeatedRead ? "\(group.title) ×\(group.steps.count)" : group.title)
                    } else {
                        finishRun()
                        let failure = [step.title, step.detail].compactMap { $0 }.joined(separator: " · ")
                        summaries.append("[Unfinished in DogSC: \(failure)]")
                    }
                }
                finishRun()
                return summaries.isEmpty ? nil : Message(role: .assistant, text: summaries.joined(separator: "\n"))
            case .result where message.reverted == true:
                return Message(role: .assistant, text: "[User reverted the previous turn's edits.]")
            case .activity where message.isProviderSwitch == true || message.text.hasPrefix(appLocalized("已切换到")):
                return Message(role: .assistant, text: "[The conversation moved to another AI here; continue it.]")
            default:
                return nil
            }
        }.prefix(84)
        return Array(recent.reversed()).reduced()
    }

    func startTurn(_ request: String, attachments: [Attachment], provider: Provider, prepareSpeech: Bool = false) {
        var history = Self.promptHistory(messages[...])
        if let resume = AgentBridgeServer.shared.audioContinuation(for: currentThreadID) {
            history.append(Message(role: .assistant, text: resume))
        }
        messages.append(Message(role: .user, text: request, attachments: attachments.isEmpty ? nil : attachments))
        isRunning = true
        work.start()
        streamingMessageID = nil
        let turn = UUID()
        turnID = turn
        turnStepsMessage = nil
        AgentBridgeServer.shared.beginUndoBatch(turn: turn, thread: currentThreadID)
        if AgentOperationLog.shared != nil {
            let skill = Self.skillText
            AgentBridgeServer.shared.recordDiagnostics("turn.started", turn: turn, fields: [
                "provider": provider.rawValue,
                "requestedModel": provider == .codex ? codexModel : (selectedCLIModel?.slug ?? ""),
                "modelLabel": modelLabel,
                "effort": cliEffort,
                "request": request,
                "skillSHA256": AgentOperationLog.digest(Data(skill.utf8)),
                "skill": skill,
                "history": history.map { ["role": $0.role.rawValue, "text": $0.text] },
                "attachments": attachments.map { ["kind": $0.kind.rawValue, "name": $0.name, "path": $0.path] },
            ])
        }
        AgentBridgeServer.shared.activityHandler = { [weak self] summary in
            guard self?.acceptsOutput(from: turn) == true else { return }
            self?.appendStep(AgentChatModel.Step(title: summary))
        }
        AgentBridgeServer.shared.stepHandler = { [weak self] step in
            guard let self, self.acceptsOutput(from: turn) else { return }
            if provider == .gemini { self.antigravitySession?.noteProgress() }
            self.appendStep(step)
        }
        AgentBridgeServer.shared.liveProgress = work
        AgentBridgeServer.shared.timelineActivity.onEvent = { [weak self] event in
            guard let self, event.turn == turn, self.acceptsOutput(from: turn) else { return }
            if provider == .gemini { self.antigravitySession?.noteProgress() }
            if event.phase == .resolved || (event.method == "audio.prepare" && event.isActive) {
                self.work.begin(event.call, method: event.method, detail: event.detail)
            } else if event.method == "audio.prepare" {
                self.work.end(event.call)
            }
        }
        let command = provider.executable
        let endpoint = AgentBridgeServer.shared.endpoint
        Task {
            let executable = await AgentCLI.resolvedPath(for: command)
            guard acceptsOutput(from: turn) else { return }
            guard let endpoint, endpoint.session == AgentBridgeServer.shared.endpoint?.session else {
                finish(reply: nil, error: appLocalized("项目还没有准备好，请稍后再试。"))
                return
            }
            if prepareSpeech, executable != nil {
                AgentBridgeServer.shared.prepareSpeechForShortcut(turn: turn)
            }
            switch provider {
            case .codex: runCodex(endpoint: endpoint, executable: executable, request: request, attachments: attachments, history: history)
            case .claude: runClaude(endpoint: endpoint, executable: executable, request: request, attachments: attachments, history: history)
            case .gemini: runAntigravity(endpoint: endpoint, executable: executable, request: request, attachments: attachments, history: history)
            }
        }
    }

    func stop() {
        guard !isStopping else { return }
        queued = []
        interruptRequested = false
        requestStop(interrupting: false)
    }

    func requestStop(interrupting: Bool) {
        guard isRunning, !isStopping else { return }
        stopRequested = true
        interruptRequested = interrupting
        isStopping = true
        work.stop(appLocalized(interrupting ? "正在打断…" : "正在停止…"))
        AgentBridgeServer.shared.recordDiagnostics("turn.stopRequested", turn: turnID,
            fields: ["intent": interrupting ? "interrupt" : "stop"])
        if let session = antigravitySession, process === session.process {
            session.cancel()
        } else if let process { AgentProcessCancellation.request(process) }
        AgentBridgeServer.shared.cancelRunning()
        if process == nil { finish(reply: nil, turn: turnID) }
    }

    func interruptWithQueued() {
        guard !isStopping, !queued.isEmpty else { return }
        guard isRunning else { sendQueued(); return }
        requestStop(interrupting: true)
    }

    func removeQueued(at index: Int) {
        guard queued.indices.contains(index) else { return }
        queued.remove(at: index)
    }

    var needsTerminationWait: Bool {
        isRunning || antigravitySession?.process.isRunning == true || codexLoginProcess?.isRunning == true
    }

    func closeIdleAntigravitySession() {
        guard !isRunning else { return }
        antigravitySession?.cancel()
        antigravitySession = nil
    }

    func prepareForTermination() async -> Bool {
        if let login = codexLoginProcess, login.isRunning {
            AgentProcessCancellation.request(login)
        }
        let idle = isRunning ? nil : antigravitySession
        if isRunning { stop() }
        idle?.cancel()
        if idle != nil { antigravitySession = nil }
        let deadline = Date().addingTimeInterval(8)
        while (isRunning || idle?.process.isRunning == true || codexLoginProcess?.isRunning == true),
              Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !isRunning else { return false }
        if let leftover = antigravitySession {
            closeIdleAntigravitySession()
            while leftover.process.isRunning, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return !leftover.process.isRunning
        }
        return idle?.process.isRunning != true
    }

    func closeIdleSessionsForTermination() {
        closeIdleAntigravitySession()
        if let login = codexLoginProcess, login.isRunning {
            AgentProcessCancellation.request(login)
        }
    }

    func sendQueued() {
        guard !queued.isEmpty, !isRunning, let provider else { return }
        let text = queued.map(\.text).joined(separator: "\n")
        let attachments = queued.flatMap(\.attachments)
        let prepareSpeech = queued.count == 1 && queued[0].prepareSpeech
        queued = []
        startTurn(text, attachments: attachments, provider: provider, prepareSpeech: prepareSpeech)
    }

    nonisolated func postActivity(_ update: Activity, turn: UUID?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, acceptsOutput(from: turn) else { return }
            setLiveActivity(update)
        }
    }

    func setLiveActivity(_ update: Activity) {
        guard isRunning, !isStopping else { return }
        if activity == update {
            pendingLiveActivity = nil
            work.update(update)
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let samePhase = activity?.kind == update.kind && activity?.title == update.title
        if samePhase, now - lastActivityPublishAt < 0.06 {
            pendingLiveActivity = update
            if pendingActivityFlushTask == nil {
                pendingActivityFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(60))
                    guard let self, !Task.isCancelled else { return }
                    self.pendingActivityFlushTask = nil
                    guard self.isRunning, !self.isStopping, let pending = self.pendingLiveActivity else { return }
                    self.pendingLiveActivity = nil
                    if self.activity?.kind == pending.kind, self.activity?.title == pending.title, self.activity != pending {
                        self.lastActivityPublishAt = CFAbsoluteTimeGetCurrent()
                        self.work.update(pending)
                    }
                }
            }
            return
        }

        pendingActivityFlushTask?.cancel()
        pendingActivityFlushTask = nil
        pendingLiveActivity = nil
        lastActivityPublishAt = now
        work.update(update)
    }

    func appendStep(_ received: Step) {
        var step = received
        let now = Date()
        step.completedAfter = work.startedAt.map { max(0, now.timeIntervalSince($0)) }
        pendingLiveActivity = nil
        work.record(step, at: now)
        streamingMessageID = nil
        if let id = turnStepsMessage, let index = messages.lastIndex(where: { $0.id == id }), index == messages.count - 1 {
            messages[index].steps?.append(step)
        } else {
            let message = Message(role: .steps, text: "", steps: [step], turn: turnID)
            turnStepsMessage = message.id
            messages.append(message)
        }
    }

    func acceptsOutput(from turn: UUID?) -> Bool {
        isRunning && !isStopping && turn != nil && turnID == turn
    }

    func finish(reply: String?, error: String? = nil, action: Message.Action? = nil,
                        detail: String? = nil, turn expectedTurn: UUID? = nil, collectMedia: Bool = true) {
        guard isRunning, expectedTurn == nil || expectedTurn == turnID else { return }
        streamingFlushTask?.cancel()
        streamingFlushTask = nil
        pendingActivityFlushTask?.cancel()
        pendingActivityFlushTask = nil
        pendingLiveActivity = nil
        pendingStreamTexts = []
        streamingMessageID = nil
        if hasUnsavedStreamingEdits {
            saveConversation()
        }
        if collectMedia { AgentBridgeServer.shared.collectWorkspaceMedia() }
        let changes = AgentBridgeServer.shared.endUndoBatch()
        let elapsed = work.startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let stopped = stopRequested
        if !changes.isEmpty, let turnID {
            messages.append(Message(role: .result, text: appLocalized("本轮修改已应用"),
                                    changes: changes, turn: turnID))
        }
        if !stopped, let reply, !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(Message(role: .assistant, text: reply.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if !stopped, error == nil, let last = messages.lastIndex(where: { $0.role == .assistant }),
           last > (messages.lastIndex(where: { $0.role == .user }) ?? -1) {
            messages[last].meta = [modelLabel, Self.elapsedText(elapsed)].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if AgentOperationLog.shared != nil {
            let first = messages.lastIndex(where: { $0.role == .user }) ?? messages.startIndex
            AgentBridgeServer.shared.recordDiagnostics("turn.finished", turn: turnID, fields: [
                "status": stopped ? "cancelled" : (error == nil ? "succeeded" : "failed"),
                "durationMS": elapsed * 1_000,
                "timing": AgentBridgeServer.shared.turnTiming?.summary() ?? [:],
                "error": error as Any? ?? NSNull(),
                "detail": detail as Any? ?? NSNull(),
                "messages": messages[first...].map {
                    ["role": $0.role.rawValue, "text": $0.text,
                     "steps": ($0.steps ?? []).map(\.title)] as [String: Any]
                },
                "changes": changes.map { ["label": $0.label, "value": $0.value] },
            ])
        }
        let continues = interruptRequested && !queued.isEmpty
        stopRequested = false
        if let error, !stopped { messages.append(Message(role: .error, text: error, action: action, detail: detail)) }
        if stopped, !continues { messages.append(Message(role: .activity, text: appLocalized("已停止"))) }
        isRunning = false
        isStopping = false
        work.reset()
        turnID = nil
        turnStepsMessage = nil
        process = nil
        AgentBridgeServer.shared.activityHandler = nil
        AgentBridgeServer.shared.stepHandler = nil
        AgentBridgeServer.shared.timelineActivity.onEvent = nil
        AgentBridgeServer.shared.liveProgress = nil
        interruptRequested = false
        if continues {
            messages.append(Message(role: .activity, text: appLocalized("已打断，继续处理你的新消息")))
        }
        if !queued.isEmpty, !stopped || continues {
            DispatchQueue.main.async { [weak self] in self?.sendQueued() }
        }
    }

    nonisolated static func toolTitle(_ raw: String) -> String {
        let soundTool = raw.replacingOccurrences(of: "mcp__codex_apps__", with: "")
        switch soundTool {
        case "sound.generate_audio", "sound_generate_audio", "sound.extend_audio", "sound_extend_audio":
            return appLocalized("正在用 Sound 生成音频")
        case "sound.get_audio_result", "sound_get_audio_result":
            return appLocalized("正在检查 Sound 生成结果")
        default: break
        }
        let name = (Self.toolNames[raw] ?? raw).replacingOccurrences(of: "mcp__dogsc__", with: "").replacingOccurrences(of: "dogsc.", with: "")
            .replacingOccurrences(of: "dogsc__", with: "")
        switch name {
        case "project_summary": return appLocalized("正在读取项目信息")
        case "canvas_snapshot": return appLocalized("正在看当前画面")
        case "canvas_review": return appLocalized("正在对照原片画面")
        case "subtitles_get": return appLocalized("正在读取字幕")
        case "audio.prepare": return appLocalized("正在准备口播音频")
        case "audio_transcribe": return appLocalized("正在转写音频")
        case "audio_analyze_edits": return appLocalized("正在分析语音与停顿")
        case "audio_preview_cuts": return appLocalized("正在预览剪辑后的口播")
        case "subtitles_set", "subtitles_set_from_words", "subtitles_update_text": return appLocalized("正在写入字幕")
        case "subtitles_align_to_speech": return appLocalized("正在对齐字幕")
        case "html_create": return appLocalized("正在制作动效")
        case "html_update": return appLocalized("正在更新动效")
        case "html_preview": return appLocalized("正在预览动效")
        case "sound_create": return appLocalized("正在制作音效")
        case "sound_download": return appLocalized("正在下载音效")
        case "timeline_get", "timeline_inspect": return appLocalized("正在查看时间线")
        case "timeline_cut", "timeline_update": return appLocalized("正在剪辑")
        case "timeline_remove": return appLocalized("正在删除片段")
        case "pointer_events": return appLocalized("正在查看鼠标点击")
        case "zoom_add": return appLocalized("正在添加缩放")
        case "motion3d_add": return appLocalized("正在添加 3D 运镜")
        case "marker_add": return appLocalized("正在添加时间线标记")
        case "highlight_add": return appLocalized("正在添加画面标注")
        case "settings_get": return appLocalized("正在查看设置")
        case "settings_set": return appLocalized("正在调整设置")
        case "app_help": return appLocalized("正在查看使用说明")
        case "timeline_add_audio": return appLocalized("正在添加音频")
        case "timeline_add_video", "timeline_add_sticker": return appLocalized("正在放置素材")
        case "timeline_insert_black": return appLocalized("正在插入黑场")
        case "media_list": return appLocalized("正在查看素材箱")
        case "image_download": return appLocalized("正在下载图片")
        case "media_import": return appLocalized("正在导入素材")
        case "template_read": return appLocalized("正在查看动效模板")
        case "audio_export": return appLocalized("正在导出音频")
        case "Read", "read_file", "ReadFile": return appLocalized("正在读文件")
        case "Write", "Edit", "write_file", "replace", "WriteFile": return appLocalized("正在写文件")
        case "Bash", "run_shell_command", "Shell": return appLocalized("正在运行命令")
        case "WebSearch", "google_web_search", "WebFetch", "web_fetch": return appLocalized("正在搜索资料")
        default: return appLocalized("正在处理")
        }
    }

    nonisolated private static let toolNames = Dictionary(uniqueKeysWithValues: AgentToolCatalog.all.map { ($0.method, $0.name) })

    static func elapsedText(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? String(format: appLocalized("%lld 秒"), Int64(max(s, 1)))
            : String(format: appLocalized("%lld 分 %lld 秒"), Int64(s / 60), Int64(s % 60))
    }

    func revert(_ messageID: UUID) -> Bool {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              let turn = messages[index].turn,
              !isRunning, AgentBridgeServer.shared.revert(turn: turn) else { return false }
        messages[index].reverted = true
        return true
    }

    func canRevert(_ message: Message) -> Bool {
        guard message.reverted != true, let turn = message.turn else { return false }
        return AgentBridgeServer.shared.canRevert(turn: turn)
    }

    func preview(at time: Double) { AgentBridgeServer.shared.preview(at: time) }
    func locate(_ time: Double) { AgentBridgeServer.shared.locate(time) }

    func retry(_ messageID: UUID) {
        guard !isRunning, let index = messages.firstIndex(where: { $0.id == messageID }),
              let userIndex = messages[..<index].lastIndex(where: { $0.role == .user }) else { return }
        let user = messages[userIndex]
        if !messages[(index + 1)...].contains(where: { $0.role == .user }) {
            messages.removeSubrange(index...)
            if userIndex == messages.count - 1 { messages.removeLast() }
        }
        pendingAttachments = user.attachments ?? []
        send(user.text)
    }

    static let skillText: String = {
        guard let url = Bundle.main.url(forResource: "DogSC-Skill", withExtension: "md", subdirectory: "Agent"),
              var text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        if text.hasPrefix("---"),
           let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            text = String(text[end.upperBound...])
        }
        if let start = text.range(of: "<!-- external-client -->"),
           let end = text.range(of: "<!-- /external-client -->", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    static func staticSystemBriefing(workspace: URL) -> String {
        """
        你是 DogSC（丝滑录屏）内置的剪辑助手。请在用户需求范围内调用 DogSC MCP 工具完成操作，并用用户的语言简短汇报你检查或修改的内容。
        多阶段任务在确认素材情况、完成关键修改或发现问题时，给用户一句简短的进展，说明已确认的结果和下一步。用作品中的对象或时间点说明，避免重复报数、输出内部推理或猜测进度。
        只操作发起本次对话的编辑器。若 DogSC 连接失效，停止并告知用户，不自行打开应用、改用其他连接或直接修改工程文件。
        交付已保存的本地文件时，用文件名作为 Markdown 链接文字，目标写真实的本地绝对路径，形如 [字幕.srt](</完整路径/字幕.srt>)。不要列出临时文件。
        本次对话的临时工作目录为：\(workspace.path)（用于存放临时脚本、转写或预览文件）。

        \(skillText)
        """
    }

    static func historyBlock(_ history: [Message]) -> String {
        guard !history.isEmpty else { return "" }
        let lines = history.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }
        return "Conversation so far:\n" + lines.joined(separator: "\n") + "\n\n"
    }

    static func tomlQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    static var mcpPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dogsc-mcp").path
    }

    static let codexAudioBriefing = """
    当前使用 Codex。视频、动效和字幕需要生成新声音时，使用 OpenAI Sound（audiogen:generate-audio）。若工具未列出，搜索 connector_openai_audiogen 的 sound.generate_audio、sound.extend_audio 和 sound.get_audio_result。若技能未列出，可查找 Codex 已安装的官方 audiogen 插件中的 skills/generate-audio/SKILL.md。无法使用时说明缺口，继续独立的画面工作，勿改用本地合成。
    """

}
