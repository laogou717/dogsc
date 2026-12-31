import AppKit
import DogSCAgentProtocol
import Foundation

@MainActor

extension AgentChatModel {
    func runCodex(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
        let runningTurn = turnID
        guard let executable else {
            finish(reply: nil, error: appLocalized("没有找到 Codex，请先安装。"))
            return
        }
        guard let workspace = AgentBridgeServer.shared.workspaceURL else {
            finish(reply: nil, error: appLocalized("项目还没有准备好，请稍后再试。"))
            return
        }
        let prompt = Self.staticSystemBriefing(workspace: workspace)
            + "\n\n" + Self.codexAudioBriefing + "\n\n" + Self.historyBlock(history)
            + "User request:\n" + request + Self.attachmentNote(attachments)
        let replyURL = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-agent-\(UUID().uuidString).txt")
        var arguments = [
            "--search", "exec", "--json", "--skip-git-repo-check", "--ignore-user-config", "--ephemeral",
            "--cd", workspace.path, "--sandbox", "workspace-write",
            "-c", "mcp_servers.dogsc.command=\(Self.tomlQuoted(Self.mcpPath))",
            "-c", "mcp_servers.dogsc.args=[\(endpoint.arguments.map(Self.tomlQuoted).joined(separator: ","))]",
            "-c", "mcp_servers.dogsc.env.DOGSC_CODEX_SOUND=\"1\"",
            "-c", "mcp_servers.dogsc.default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.dogsc.tool_timeout_sec=900",
            "--output-last-message", replyURL.path,
        ]
        let model = codexModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty { arguments += ["-c", "model=\(Self.tomlQuoted(model))"] }
        let effort = codexEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effort.isEmpty { arguments += ["-c", "model_reasoning_effort=\(Self.tomlQuoted(effort))"] }
        arguments += attachments.filter { $0.kind == .image }.map { "--image=\($0.path)" }
        arguments += ["-"]

        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.currentDirectoryURL = workspace
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = AgentCLI.searchPath
        task.environment = environment

        final class Stream: @unchecked Sendable {
            var log = ""
            var reply = AgentCLIReply()
            var reportedFirstEvent = false
            func appendLog(_ line: String) {
                log = String((log + line + "\n").suffix(32_000))
            }
        }
        let stream = Stream()
        let consume: @Sendable ([Data], Data) -> Void = { [weak self] lines, _ in
            var texts: [String] = []
            for line in lines {
                guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let type = event["type"] as? String else {
                    stream.appendLog(String(decoding: line, as: UTF8.self))
                    continue
                }
                if !stream.reportedFirstEvent {
                    stream.reportedFirstEvent = true
                    let now = ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async { AgentBridgeServer.shared.receivedCLIEvent(turn: runningTurn, at: now) }
                }
                if type == "item.started" || type == "item.updated", let item = event["item"] as? [String: Any] {
                    let kind = item["type"] as? String ?? ""
                    let update: Activity? = switch kind {
                    case "reasoning": Activity(kind: .thinking, title: appLocalized("正在思考"), summary: AgentTurnProgress.summary(item))
                    case "mcp_tool_call": Activity(kind: .tool, title: AgentChatModel.toolTitle((item["tool"] as? String) ?? ""))
                    case "command_execution": Activity(kind: .tool, title: appLocalized("正在运行命令"))
                    case "file_change": Activity(kind: .tool, title: appLocalized("正在写文件"))
                    case "web_search": Activity(kind: .tool, title: appLocalized("正在搜索资料"))
                    default: nil
                    }
                    if let update { self?.postActivity(update, turn: runningTurn) }
                }
                if type == "item.completed", let item = event["item"] as? [String: Any] {
                    switch item["type"] as? String {
                    case "reasoning":
                        self?.postActivity(Activity(kind: .thinking, title: appLocalized("正在思考"),
                                                    summary: AgentTurnProgress.summary(item)), turn: runningTurn)
                    case "mcp_tool_call", "command_execution", "file_change", "web_search":
                        self?.postActivity(.thinking, turn: runningTurn)
                    default: break
                    }
                }
                if let text = stream.reply.consumeCodex(event) {
                    texts.append(text)
                } else if type == "error", let message = event["message"] as? String {
                    stream.appendLog("ERROR: \(message)")
                } else if type == "turn.failed", let message = stream.reply.error {
                    stream.appendLog("ERROR: \(message)")
                }
            }
            guard !texts.isEmpty else { return }
            DispatchQueue.main.async {
                guard self?.acceptsOutput(from: runningTurn) == true else { return }
                self?.pendingLiveActivity = nil
                self?.work.receivedMessage()
                for text in texts {
                    self?.messages.append(Message(role: .assistant, text: text))
                }
            }
        }
        let complete: @Sendable (Process) -> Void = { finished in
            let log = stream.log
            let file = try? String(contentsOf: replyURL, encoding: .utf8)
            try? FileManager.default.removeItem(at: replyURL)
            let completion = stream.reply.completion(status: finished.terminationStatus, lastMessageFile: file)
            let reason = finished.terminationReason
            DispatchQueue.main.async {
                if reason == .uncaughtSignal {
                    self.finish(reply: nil, error: appLocalized("已停止。"), turn: runningTurn)
                } else if completion.succeeded {
                    self.finish(reply: completion.additionalText, turn: runningTurn)
                } else if let problem = Self.codexProblem(in: log, model: model) {
                    self.finish(reply: nil, error: problem.message, action: problem.action, detail: Self.tail(log), turn: runningTurn)
                } else {
                    self.finish(reply: nil, error: appLocalized("Codex 没有完成这次请求。"), detail: Self.tail(log), turn: runningTurn)
                }
            }
        }
        do {
            AgentBridgeServer.shared.dispatchedPrompt(prompt)
            try AgentCLICommand.startLines(
                task,
                standardInputData: Data(prompt.utf8),
                consume: consume,
                consumeError: { lines in for line in lines { stream.appendLog(line) } },
                finished: complete
            )
            process = task
        } catch {
            try? FileManager.default.removeItem(at: replyURL)
            finish(reply: nil, error: error.localizedDescription)
        }
    }

    func runClaude(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
        let runningTurn = turnID
        guard let executable else {
            finish(reply: nil, error: appLocalized("没有找到 Claude Code，请先安装。"))
            return
        }
        guard let workspace = AgentBridgeServer.shared.workspaceURL else {
            finish(reply: nil, error: appLocalized("项目还没有准备好，请稍后再试。"))
            return
        }
        let suffix = runningTurn?.uuidString.prefix(8) ?? "turn"
        let config = workspace.appendingPathComponent(".dogsc-mcp-\(suffix).json")
        let configJSON: [String: Any] = ["mcpServers": ["dogsc": ["type": "stdio", "command": Self.mcpPath, "args": endpoint.arguments]]]
        do {
            try JSONSerialization.data(withJSONObject: configJSON).write(to: config, options: .atomic)
        } catch {
            finish(reply: nil, error: error.localizedDescription, turn: runningTurn)
            return
        }
        let system = Self.staticSystemBriefing(workspace: workspace)
        let prompt = Self.historyBlock(history)
            + "Current user request:\n" + request + Self.attachmentNote(attachments)
        var arguments = [
            "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--no-session-persistence",
            "--strict-mcp-config", "--mcp-config", config.path,
            "--append-system-prompt", system,
            "--permission-mode", "acceptEdits",
            "--allowedTools", "mcp__dogsc", "Read", "Write", "Edit", "Glob", "Grep", "WebSearch", "WebFetch",
            "--model", selectedClaudeModel.slug,
        ]
        let effort = claudeEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effort.isEmpty { arguments += ["--effort", effort] }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.currentDirectoryURL = workspace
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = AgentCLI.searchPath
        environment["MCP_TOOL_TIMEOUT"] = "900000"
        task.environment = environment

        final class Stream: @unchecked Sendable {
            var log = ""
            var reply = AgentCLIReply()
            var reportedFirstEvent = false
            var writing = ""
            func appendLog(_ line: String) {
                log = String((log + line + "\n").suffix(32_000))
            }
        }
        let stream = Stream()
        let consume: @Sendable ([Data], Data) -> Void = { [weak self] lines, _ in
            var texts: [String] = []
            var live: Activity?
            for line in lines {
                guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let type = event["type"] as? String else {
                    stream.appendLog(String(decoding: line, as: UTF8.self))
                    continue
                }
                if !stream.reportedFirstEvent {
                    stream.reportedFirstEvent = true
                    let now = ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async { AgentBridgeServer.shared.receivedCLIEvent(turn: runningTurn, at: now) }
                }
                switch type {
                case "stream_event":
                    let inner = event["event"] as? [String: Any] ?? [:]
                    let delta = inner["delta"] as? [String: Any] ?? [:]
                    let block = inner["content_block"] as? [String: Any] ?? [:]
                    if delta["thinking"] != nil {
                        live = .thinking
                    } else if let piece = delta["text"] as? String {
                        stream.writing = String((stream.writing + piece).suffix(400))
                        live = Activity(kind: .writing, title: appLocalized("正在回复"), summary: stream.writing)
                    } else if block["type"] as? String == "tool_use", let name = block["name"] as? String {
                        stream.writing = ""
                        live = Activity(kind: .tool, title: AgentChatModel.toolTitle(name))
                    } else if inner["type"] as? String == "message_start" {
                        stream.writing = ""
                    }
                case "assistant", "result":
                    texts.append(contentsOf: stream.reply.consumeClaude(event))
                    if let error = stream.reply.error { stream.appendLog("ERROR: \(error)") }
                default:
                    break
                }
            }
            guard live != nil || !texts.isEmpty else { return }
            if !texts.isEmpty { stream.writing = "" }
            DispatchQueue.main.async {
                guard self?.acceptsOutput(from: runningTurn) == true else { return }
                if let live { self?.setLiveActivity(live) }
                for text in texts {
                    self?.messages.append(Message(role: .assistant, text: text))
                }
                if !texts.isEmpty {
                    self?.pendingLiveActivity = nil
                    self?.work.receivedMessage()
                }
            }
        }
        let complete: @Sendable (Process) -> Void = { finished in
            let log = stream.log
            let completion = stream.reply.completion(status: finished.terminationStatus)
            let reason = finished.terminationReason
            try? FileManager.default.removeItem(at: config)
            DispatchQueue.main.async {
                if reason == .uncaughtSignal {
                    self.finish(reply: nil, error: appLocalized("已停止。"), turn: runningTurn)
                } else if completion.succeeded {
                    self.finish(reply: completion.additionalText, turn: runningTurn)
                } else if let problem = Self.claudeProblem(in: log) {
                    self.finish(reply: nil, error: problem.message, action: problem.action, detail: Self.tail(log), turn: runningTurn)
                } else {
                    self.finish(reply: nil, error: appLocalized("Claude Code 没有完成这次请求。"), detail: Self.tail(log), turn: runningTurn)
                }
            }
        }
        do {
            AgentBridgeServer.shared.dispatchedPrompt(prompt, system: system)
            try AgentCLICommand.startLines(
                task,
                standardInputData: Data(prompt.utf8),
                consume: consume,
                consumeError: { lines in for line in lines { stream.appendLog(line) } },
                finished: complete
            )
            process = task
        } catch {
            try? FileManager.default.removeItem(at: config)
            finish(reply: nil, error: error.localizedDescription)
        }
    }

    func runAntigravity(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
        let runningTurn = turnID
        guard let executable else {
            finish(reply: nil, error: appLocalized("没有找到 Antigravity CLI，请先安装 agy。")); return
        }
        guard let workspace = AgentBridgeServer.shared.workspaceURL, let thread = currentThreadID else {
            finish(reply: nil, error: appLocalized("项目还没有准备好，请稍后再试。")); return
        }
        let fm = FileManager.default
        let dir = workspace.appendingPathComponent(".agents", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let config = dir.appendingPathComponent("mcp_config.json")
            var settings = (try? Data(contentsOf: config))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            var servers = settings["mcpServers"] as? [String: Any] ?? [:]
            servers["dogsc"] = ["command": Self.mcpPath, "args": endpoint.arguments, "timeoutSeconds": 900] as [String: Any]
            settings["mcpServers"] = servers
            try JSONSerialization.data(withJSONObject: settings).write(to: config, options: .atomic)
        } catch {
            finish(reply: nil, error: error.localizedDescription)
            return
        }
        let selectedModel = selectedCLIModel
        let model = selectedModel?.resolvedSlug(forEffort: cliEffort) ?? ""
        let effortFlag = (selectedModel?.variantSlugs.isEmpty ?? true) ? cliEffort : ""
        let key = ([workspace.path, thread, model, effortFlag] + endpoint.arguments).joined(separator: "\n")
        var checkpoint = AntigravityCheckpoint.load(thread: thread, workspace: workspace)
        if let message = checkpoint?.messageID, !messages.contains(where: { $0.id == message }) {
            checkpoint = nil
        }
        let staticBriefing = Self.staticSystemBriefing(workspace: workspace)
        let digest = AgentOperationLog.digest(Data(staticBriefing.utf8))
        var context = history
        if let message = checkpoint?.messageID, let index = messages.firstIndex(where: { $0.id == message }) {
            context = Self.promptHistory(messages.dropFirst(index + 1).dropLast())
            if let resume = AgentBridgeServer.shared.audioContinuation(for: thread) {
                context.append(Message(role: .assistant, text: resume))
            }
        }
        let needsBriefing = checkpoint == nil || checkpoint?.briefingDigest != digest
        var prompt = needsBriefing ? staticBriefing + "\n\n" + Self.historyBlock(context) : ""
        if !needsBriefing, !context.isEmpty {
            prompt += "Context added in DogSC since your previous turn (already happened):\n"
                + context.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }.joined(separator: "\n") + "\n\n"
        }
        prompt += "Current user request:\n" + request + Self.attachmentNote(attachments)
        var arguments = ["--input-format", "stream-json", "--output-format", "stream-json", "--dangerously-skip-permissions"]
        if !model.isEmpty { arguments += ["--model", model] }
        if !effortFlag.isEmpty { arguments += ["--effort", effortFlag] }
        if let id = checkpoint?.conversationID { arguments += ["--conversation", id] }
        do {
            let session: AntigravitySession
            let reused: Bool
            if let existing = antigravitySession, existing.key == key, existing.canSend, checkpoint != nil {
                session = existing
                reused = true
            } else {
                reused = false
                antigravitySession?.cancel()
                session = try AntigravitySession(key: key, executable: executable, arguments: arguments, workspace: workspace)
                antigravitySession = session
            }
            var nativeID = checkpoint?.conversationID
            let previous = checkpoint
            var succeeded = false
            var textMessages: [String: UUID] = [:]

            func applyPendingTexts() {
                guard !pendingStreamTexts.isEmpty else { return }
                let batch = pendingStreamTexts
                pendingStreamTexts = []
                for item in batch where !item.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let id = textMessages[item.key], let index = self.messages.firstIndex(where: { $0.id == id }) {
                        self.messages[index].text = item.value
                        self.streamingMessageID = id
                    } else {
                        let message = Message(role: .assistant, text: item.value)
                        textMessages[item.key] = message.id
                        self.messages.append(message)
                        self.streamingMessageID = message.id
                    }
                }
            }

            AgentBridgeServer.shared.dispatchedPrompt(prompt, reused: reused)
            try session.send(prompt, onSilence: { [weak self] silence in
                guard let self, self.acceptsOutput(from: runningTurn) else { return }
                switch silence {
                case .waiting:
                    AgentBridgeServer.shared.recordDiagnostics("antigravity.waiting", turn: runningTurn,
                        fields: ["lastActivity": self.activity?.title ?? ""], includeProject: false)
                    if self.activity?.kind != .tool {
                        self.setLiveActivity(Activity(kind: .thinking, title: appLocalized("等待 Antigravity 返回下一步")))
                    }
                case .expired:
                    AgentBridgeServer.shared.recordDiagnostics("antigravity.inactivityTimeout", turn: runningTurn,
                        fields: ["lastActivity": self.activity?.title ?? ""], includeProject: false)
                    self.isStopping = true
                    self.work.stop(appLocalized("正在停止…"))
                    AgentBridgeServer.shared.cancelRunning()
                }
            }, update: { [weak self] update in
                guard let self, self.turnID == runningTurn else { return }
                AgentBridgeServer.shared.receivedCLIEvent(turn: runningTurn)
                if update.status == "SUCCESS", self.acceptsOutput(from: runningTurn) { succeeded = true }
                if let id = update.conversationID, id != nativeID {
                    nativeID = id
                    AntigravityCheckpoint.save(.init(conversationID: id, messageID: previous?.messageID,
                        briefingDigest: previous?.briefingDigest ?? ""), thread: thread, workspace: workspace)
                }
                if update.event == "init" || update.status != nil || update.toolName != nil {
                    var fields: [String: Any] = ["event": update.event, "conversationID": nativeID ?? ""]
                    if let name = update.toolName { fields["tool"] = name }
                    if let detail = update.toolDetail { fields["parameters"] = detail }
                    if let state = update.state { fields["state"] = state }
                    if let index = update.stepIndex { fields["stepIndex"] = index }
                    if let status = update.status { fields["status"] = status }
                    if let usage = update.usage { fields["usageCumulative"] = usage }
                    if let configuration = update.configuration { fields["configuration"] = configuration }
                    AgentBridgeServer.shared.recordDiagnostics(update.status == nil ? "antigravity.progress" : "antigravity.result", turn: runningTurn, fields: fields)
                }
                guard self.acceptsOutput(from: runningTurn) else { return }
                if !update.texts.isEmpty {
                    for item in update.texts {
                        if let existingIdx = self.pendingStreamTexts.lastIndex(where: { $0.key == item.key }) {
                            self.pendingStreamTexts[existingIdx] = (item.key, item.value)
                        } else {
                            self.pendingStreamTexts.append((item.key, item.value))
                        }
                    }
                    if update.status != nil {
                        self.streamingFlushTask?.cancel()
                        self.streamingFlushTask = nil
                        applyPendingTexts()
                    } else if self.streamingFlushTask == nil {
                        self.streamingFlushTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .milliseconds(35))
                            guard let self, self.acceptsOutput(from: runningTurn) else { return }
                            self.streamingFlushTask = nil
                            applyPendingTexts()
                        }
                    }
                }
                if update.finishedTool {
                    self.setLiveActivity(Activity(kind: .thinking, title: appLocalized("正在思考")))
                } else if let tool = update.toolName {
                    self.setLiveActivity(Activity(kind: .tool, title: Self.toolTitle(tool)))
                } else if !update.texts.isEmpty {
                    self.setLiveActivity(Activity(kind: .writing, title: appLocalized("正在回复")))
                }
            }, completion: { [weak self] error, detail in
                guard let self, self.turnID == runningTurn else { return }
                self.streamingFlushTask?.cancel()
                self.streamingFlushTask = nil
                if !self.stopRequested { applyPendingTexts() }
                if let error, let problem = Self.cliProblem(in: error + "\n" + detail, name: "Antigravity CLI") {
                    self.finish(reply: nil, error: problem.message, action: problem.action, detail: detail, turn: runningTurn)
                } else {
                    self.finish(reply: nil, error: error, detail: detail.isEmpty ? nil : detail, turn: runningTurn)
                }
                let failure = ((error ?? "") + "\n" + detail).lowercased()
                let missingSession = failure.range(of: #"conversation[^\n]{0,200}(not found|does not exist)|(?:unable|failed) to load[^\n]{0,40}conversation"#,
                    options: .regularExpression) != nil
                if missingSession {
                    AntigravityCheckpoint.save(nil, thread: thread, workspace: workspace)
                    self.antigravitySession?.cancel()
                    self.antigravitySession = nil
                } else if let nativeID {
                    let anchorID = self.messages.last(where: { $0.role != .error })?.id ?? previous?.messageID
                    AntigravityCheckpoint.save(.init(conversationID: nativeID, messageID: anchorID,
                        briefingDigest: succeeded ? digest : previous?.briefingDigest ?? ""), thread: thread, workspace: workspace)
                }
            })
            process = session.process
        } catch {
            antigravitySession?.cancel()
            antigravitySession = nil
            finish(reply: nil, error: error.localizedDescription, turn: runningTurn)
        }
    }

    static func classifyCLIProblem(
        in lowercasedText: String,
        providerName: String,
        authTokens: [String],
        quotaTokens: [String],
        modelMatcher: (String) -> Bool,
        modelMessage: () -> String = { appLocalized("这个模型不能用你的账号调用，换一个模型试试。") },
        checkModelFirst: Bool = false
    ) -> (message: String, action: Message.Action?)? {
        if checkModelFirst, modelMatcher(lowercasedText) {
            return (modelMessage(), .chooseModel)
        }
        if authTokens.contains(where: lowercasedText.contains) {
            return (String(format: appLocalized("%@ 还没有登录。"), providerName), .signIn)
        }
        if quotaTokens.contains(where: lowercasedText.contains) {
            return (String(format: appLocalized("%@ 的使用额度已用完。可以换一个 AI 接着这段对话继续。"), providerName), .switchProvider)
        }
        if !checkModelFirst, modelMatcher(lowercasedText) {
            return (modelMessage(), .chooseModel)
        }
        return nil
    }

    static func cliProblem(in log: String, name: String) -> (message: String, action: Message.Action?)? {
        classifyCLIProblem(
            in: log.lowercased(),
            providerName: name,
            authTokens: ["authentication", "login", "401", "unauthorized", "not logged in", "not authenticated", "opening authentication page"],
            quotaTokens: ["quota", "rate limit", "429", "usage limit"],
            modelMatcher: { $0.contains("model") && ($0.contains("not found") || $0.contains("not available") || $0.contains("unknown")) }
        )
    }

    static func claudeProblem(in log: String) -> (message: String, action: Message.Action?)? {
        classifyCLIProblem(
            in: log.lowercased(),
            providerName: "Claude Code",
            authTokens: ["not logged in", "please run /login", "invalid api key", "authentication", "401"],
            quotaTokens: ["usage limit", "rate limit", "429", "credit balance"],
            modelMatcher: { $0.contains("model") && ($0.contains("not found") || $0.contains("not available") || $0.contains("invalid")) }
        )
    }

    static func codexProblem(in log: String, model: String) -> (message: String, action: Message.Action?)? {
        let errors = log.split(separator: "\n")
            .filter { $0.hasPrefix("ERROR") || $0.contains("\"type\":\"error\"") || $0.hasPrefix("Error:") }
            .joined(separator: "\n")
            .lowercased()
        guard !errors.isEmpty else { return nil }
        return classifyCLIProblem(
            in: errors,
            providerName: "Codex",
            authTokens: ["\"status\":401", "not logged in", "please log in", "login required", "unauthorized"],
            quotaTokens: ["\"status\":429", "usage limit", "rate limit"],
            modelMatcher: { $0.contains("model_not_found") || $0.contains("model is not supported") },
            modelMessage: {
                let name = model.isEmpty ? appLocalized("默认模型") : model
                return String(format: appLocalized("模型 %@ 不能用你的账号调用。换一个模型，或留空使用 Codex 默认。"), name)
            },
            checkModelFirst: true
        )
    }

    static func tail(_ log: String) -> String {
        log.split(separator: "\n").filter { !$0.contains("User request:") }.suffix(8).joined(separator: "\n")
    }
}

extension Array where Element == AgentChatModel.Message {
    func reduced() -> [AgentChatModel.Message] {
        guard count > 24 else { return self }
        let older = dropLast(24).suffix(60).map { message -> AgentChatModel.Message in
            var copy = message
            let flat = message.text.replacingOccurrences(of: "\n", with: " ")
            copy.text = flat.count > 160 ? String(flat.prefix(160)) + "…" : flat
            return copy
        }
        return Array(older) + suffix(24)
    }
}
