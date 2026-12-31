import AppKit
import DogSCAgentProtocol
import Foundation

@MainActor

final class AgentChatModel: ObservableObject {
    static let shared = AgentChatModel()

    enum Provider: String, CaseIterable, Identifiable {
        case codex, claude, gemini
        var id: String { rawValue }
        var title: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude Code"
            case .gemini: "Antigravity CLI"
            }
        }
        var shortTitle: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude"
            case .gemini: "Antigravity"
            }
        }
        var executable: String {
            switch self {
            case .codex: "codex"
            case .claude: "claude"
            case .gemini: "agy"
            }
        }
    }

    static let claudeModels: [CodexModel] = [
        CodexModel(slug: "opus", name: "Opus", summary: appLocalized("最强，适合复杂的多步修改和创作"),
                   efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
        CodexModel(slug: "sonnet", name: "Sonnet", summary: appLocalized("主力模型，日常修改的首选"),
                   efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium"),
        CodexModel(slug: "haiku", name: "Haiku", summary: appLocalized("更快，适合改字幕、调参数"),
                   efforts: ["low", "medium", "high"], defaultEffort: "low"),
    ]

    enum CodexAccount: Equatable { case unknown, checking, signedIn, signedOut, signingIn }

    struct CodexModel: Identifiable, Hashable {
        let slug: String
        let name: String
        let summary: String
        let efforts: [String]
        let defaultEffort: String
        var variantSlugs: [String: String] = [:]
        var id: String { slug }

        func resolvedSlug(forEffort effort: String) -> String {
            guard !variantSlugs.isEmpty else { return slug }
            return variantSlugs[effort] ?? variantSlugs[defaultEffort] ?? slug
        }
    }

    struct Attachment: Identifiable, Equatable, Codable, Sendable {
        enum Kind: String, Codable, Sendable { case image, text }
        var id = UUID()
        var kind: Kind
        var path: String
        var name: String
        var byteSize: Int? = nil
        var lineCount: Int? = nil
    }

    struct Step: Identifiable, Equatable, Codable, Sendable {
        var id = UUID()
        var title: String
        var detail: String? = nil
        var time: Double? = nil
        var done = true
        var images: [String]? = nil
        var method: String? = nil
        var frameCount: Int? = nil
        var firstFrame: Double? = nil
        var lastFrame: Double? = nil
        var completedAfter: TimeInterval? = nil

        var readOnlyMethod: String? {
            guard done else { return nil }
            if let method {
                return Self.readOnlyMethods.contains(method) ? method : nil
            }
            let legacy: [(String, String)] = [
                ("分析了语音与停顿", "audio.analyzeEdits"),
                ("读取了项目信息", "project.summary"),
                ("读取了现有字幕", "subtitles.get"),
                ("查看了素材箱", "media.list"),
                ("查看了画面", "canvas.snapshot"),
                ("预览了动效画面", "html.preview"),
                ("查看了时间线", "timeline.inspect"),
            ]
            return legacy.first { title == $0.0 || title == appLocalized($0.0) }?.1
        }

        private static let readOnlyMethods: Set<String> = [
            "project.summary", "media.list", "timeline.get", "timeline.inspect",
            "pointer.events", "subtitles.get", "settings.get", "app.help",
            "template.read", "audio.transcribe", "audio.analyzeEdits", "audio.previewCuts", "canvas.snapshot", "canvas.review", "html.preview",
        ]
    }

    struct Activity: Equatable {
        enum Kind: Equatable { case thinking, writing, tool }
        var kind: Kind
        var title: String
        var summary: String = ""
        var progress: Double? = nil
        var detail: String? = nil
        var units: String? = nil

        static var thinking: Self { .init(kind: .thinking, title: appLocalized("正在思考")) }
    }

    struct Change: Equatable, Codable, Sendable {
        var label: String
        var value: String
    }

    struct Message: Identifiable, Equatable, Codable, Sendable {
        enum Role: String, Codable, Sendable { case user, assistant, activity, error, steps, result }
        enum Action: String, Codable, Sendable { case signIn, chooseModel, switchProvider }
        var id = UUID()
        let role: Role
        var text: String
        var action: Action? = nil
        var detail: String? = nil
        var attachments: [Attachment]? = nil
        var steps: [Step]? = nil
        var changes: [Change]? = nil
        var meta: String? = nil
        var turn: UUID? = nil
        var reverted: Bool? = nil
        var isProviderSwitch: Bool? = nil
    }

    struct ThreadSummary: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let date: Date
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp"]
    static let textExtensions: Set<String> = ["txt", "md", "markdown", "srt", "vtt", "csv", "json"]
    static let maxAttachments = 6

    @Published var pendingAttachments: [Attachment] = []

    var attachmentsFolder: URL? {
        guard let workspace = AgentBridgeServer.shared.workspaceURL else { return nil }
        let folder = workspace.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func computeAttachmentMetadata(url: URL, kind: Attachment.Kind) -> (byteSize: Int?, lineCount: Int?) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        guard kind == .text else { return (size, nil) }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return (size, nil) }
        let lines = max(1, content.split(separator: "\n", omittingEmptySubsequences: false).count)
        return (size, lines)
    }

    @discardableResult
    func attach(_ urls: [URL]) -> Bool {
        guard let folder = attachmentsFolder else { return false }
        var added = false
        for url in urls where pendingAttachments.count < Self.maxAttachments {
            let ext = url.pathExtension.lowercased()
            let kind: Attachment.Kind
            if Self.imageExtensions.contains(ext) { kind = .image }
            else if Self.textExtensions.contains(ext) { kind = .text }
            else { continue }
            let destination = folder.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
            guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else { continue }
            let meta = Self.computeAttachmentMetadata(url: destination, kind: kind)
            pendingAttachments.append(Attachment(
                kind: kind, path: destination.path, name: url.lastPathComponent,
                byteSize: meta.byteSize, lineCount: meta.lineCount
            ))
            added = true
        }
        return added
    }

    @discardableResult
    func attach(image: NSImage) -> Bool {
        guard pendingAttachments.count < Self.maxAttachments, let folder = attachmentsFolder,
              let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        let name = String(format: appLocalized("粘贴的图片 %lld.png"), Int64(pendingAttachments.count + 1))
        let destination = folder.appendingPathComponent("\(UUID().uuidString.prefix(8))-pasted.png")
        guard (try? png.write(to: destination)) != nil else { return false }
        pendingAttachments.append(Attachment(
            kind: .image, path: destination.path, name: name, byteSize: png.count, lineCount: nil
        ))
        return true
    }

    func removePendingAttachment(_ id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    @discardableResult
    func pasteAttachments(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let content = AgentAttachmentPasteboard.read(pasteboard) else { return false }
        switch content {
        case let .files(urls): attach(urls)
        case let .image(image): attach(image: image)
        }
        return true
    }

    static func attachmentNote(_ attachments: [Attachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        var note = "\n\nAttachments from the user:"
        for attachment in attachments {
            switch attachment.kind {
            case .image:
                note += "\n- Reference image \"\(attachment.name)\" (\(attachment.path)). If it shows a design, match its style:"
                    + " palette, typography, layout, spacing and motion feel. After creating motion, compare html_preview frames with it."
            case .text:
                let content = (try? String(contentsOfFile: attachment.path, encoding: .utf8)) ?? ""
                note += "\n- File \"\(attachment.name)\":\n```\n\(content.prefix(20_000))\n```"
            }
        }
        return note
    }

    @Published var provider: Provider?
    var lastDisconnectedProvider: Provider?
    @Published var messages: [Message] = [] {
        didSet {
            messagesRevision &+= 1
            saveConversationIfDue()
        }
    }
    var messagesRevision: UInt64 = 0
    @Published var streamingMessageID: UUID?
    var lastStreamingSaveAt: CFAbsoluteTime = 0
    var hasUnsavedStreamingEdits = false
    var lastActivityPublishAt: CFAbsoluteTime = 0
    var pendingLiveActivity: Activity?
    var pendingActivityFlushTask: Task<Void, Never>?
    let conversationPersistence = AgentConversationPersistence()
    var historyRevision: UInt64 = 0
    var conversationWorkspace: URL?
    var conversationURL: URL?
    @Published var isRunning = false
    @Published var isStopping = false
    var interruptRequested = false
    var stopRequested = false
    let work = AgentTurnProgress()
    var activity: Activity? { work.activity }

    var liveSteps: Message? {
        guard isRunning, let last = messages.last, last.role == .steps, last.turn == turnID else { return nil }
        return last
    }
    struct QueuedMessage: Equatable {
        let text: String
        let attachments: [Attachment]
        var prepareSpeech = false
    }
    @Published var queued: [QueuedMessage] = []
    var turnID: UUID?
    var turnStepsMessage: UUID?
    @Published var threads: [ThreadSummary] = []
    @Published var codexAccount: CodexAccount = .unknown
    @Published var codexModel: String {
        didSet { UserDefaults.standard.set(codexModel, forKey: "agent.codex.model") }
    }
    @Published var codexEffort: String {
        didSet { UserDefaults.standard.set(codexEffort, forKey: "agent.codex.effort") }
    }
    @Published var claudeModel: String {
        didSet { UserDefaults.standard.set(claudeModel, forKey: "agent.claude.model") }
    }
    @Published var claudeEffort: String {
        didSet { UserDefaults.standard.set(claudeEffort, forKey: "agent.claude.effort") }
    }
    @Published var claudeAccount: CodexAccount = .unknown
    @Published var otherModel: [String: String] = [:] {
        didSet { UserDefaults.standard.set(otherModel, forKey: "agent.cli.model") }
    }
    @Published var otherEffort: [String: String] = [:] {
        didSet { UserDefaults.standard.set(otherEffort, forKey: "agent.cli.effort") }
    }
    @Published var otherAccount: [String: CodexAccount] = [:]
    @Published var antigravityModels: [CodexModel] = []
    @Published var codexModels: [CodexModel] = []
    @Published var codexModelsFailed = false
    var isLoadingCodexModels = false

    var process: Process?
    var codexLoginProcess: Process?
    var antigravitySession: AntigravitySession?
    var streamingFlushTask: Task<Void, Never>?
    var pendingStreamTexts: [(key: String, value: String)] = []

    var selectedCodexModel: CodexModel? {
        codexModels.first { $0.slug == codexModel } ?? codexModels.first
    }

    var selectedClaudeModel: CodexModel {
        Self.claudeModels.first { $0.slug == claudeModel } ?? Self.claudeModels[1]
    }

    var cliModels: [CodexModel] {
        switch provider {
        case .claude: Self.claudeModels
        case .gemini: antigravityModels
        case .codex, nil: codexModels
        }
    }

    var selectedCLIModel: CodexModel? {
        switch provider {
        case .claude:
            return selectedClaudeModel
        case .gemini:
            let saved = otherModel[Provider.gemini.rawValue] ?? ""
            return cliModels.first { $0.slug == saved || $0.variantSlugs.values.contains(saved) } ?? cliModels.first
        case .codex, nil:
            return selectedCodexModel
        }
    }

    var cliEffort: String {
        switch provider {
        case .claude: claudeEffort
        case .gemini: otherEffort[Provider.gemini.rawValue] ?? ""
        case .codex, nil: codexEffort
        }
    }

    func selectCLIModel(_ model: CodexModel) {
        switch provider {
        case .claude:
            claudeModel = model.slug
            if !model.efforts.contains(claudeEffort) { claudeEffort = model.defaultEffort }
        case .gemini:
            let key = Provider.gemini.rawValue
            otherModel[key] = model.slug
            if !model.efforts.contains(otherEffort[key] ?? "") { otherEffort[key] = model.defaultEffort }
        case .codex, nil:
            UserDefaults.standard.set(true, forKey: "agent.codex.modelChosen")
            codexModel = model.slug
            if !model.efforts.contains(codexEffort) { codexEffort = model.defaultEffort }
        }
    }

    func setCLIEffort(_ effort: String) {
        switch provider {
        case .claude: claudeEffort = effort
        case .gemini: otherEffort[Provider.gemini.rawValue] = effort
        case .codex, nil: codexEffort = effort
        }
    }

    var cliAccount: CodexAccount {
        guard let provider else { return .unknown }
        return account(for: provider)
    }

    func account(for candidate: Provider) -> CodexAccount {
        switch candidate {
        case .codex: codexAccount
        case .claude: claudeAccount
        case .gemini: otherAccount[Provider.gemini.rawValue] ?? .unknown
        }
    }

    func refreshAccount(_ candidate: Provider) {
        switch candidate {
        case .codex: refreshCodexAccount()
        case .claude: refreshClaudeAccount()
        case .gemini: refreshAntigravityAccount()
        }
    }

    func signIn(_ candidate: Provider) {
        switch candidate {
        case .codex: signInToCodex()
        case .claude: signInToClaude()
        case .gemini:
            guard let executable = AgentCLI.path(for: candidate.executable) else { return }
            otherAccount[Provider.gemini.rawValue] = .signingIn
            let quoted = executable.replacingOccurrences(of: "'", with: "'\\''")
            _ = AgentCLI.runInTerminal("'\(quoted)'")
        }
    }

    func refreshAntigravityAccount() {
        guard otherAccount[Provider.gemini.rawValue] != .checking else { return }
        guard AgentCLI.isInstalled("agy") else { otherAccount[Provider.gemini.rawValue] = .unknown; return }
        otherAccount[Provider.gemini.rawValue] = .checking
        Self.run("agy", ["models"], timeout: 30, mergesStandardError: true) { status, output in
            let catalog = AntigravityCLI.groupedModels(from: AntigravityCLI.models(from: output))
            Task { @MainActor in
                if status == 0, !catalog.isEmpty {
                    self.antigravityModels = catalog.map {
                        CodexModel(slug: $0.slug, name: $0.name,
                                   summary: Self.antigravitySummary(name: $0.name, slug: $0.slug),
                                   efforts: $0.efforts, defaultEffort: $0.defaultEffort,
                                   variantSlugs: $0.variantSlugs)
                    }
                    let key = Provider.gemini.rawValue
                    let saved = self.otherModel[key] ?? ""
                    if !saved.isEmpty,
                       let matched = self.antigravityModels.first(where: { $0.variantSlugs.values.contains(saved) }),
                       let matchedEffort = matched.variantSlugs.first(where: { $0.value == saved })?.key {
                        self.otherModel[key] = matched.slug
                        self.otherEffort[key] = matchedEffort
                    } else if let first = self.antigravityModels.first,
                              saved.isEmpty || !self.antigravityModels.contains(where: { $0.slug == saved }) {
                        self.otherModel[key] = first.slug
                        if (self.otherEffort[key] ?? "").isEmpty || !first.efforts.contains(self.otherEffort[key] ?? "") {
                            self.otherEffort[key] = first.defaultEffort
                        }
                    }
                    self.otherAccount[Provider.gemini.rawValue] = .signedIn
                    self.messages.removeAll { $0.action == .signIn }
                } else {
                    self.otherAccount[Provider.gemini.rawValue] = Self.cliProblem(in: output, name: "Antigravity CLI")?.action == .signIn
                        ? .signedOut : .unknown
                }
            }
        }
    }

    nonisolated static func antigravitySummary(name: String, slug: String) -> String {
        let lower = (name + " " + slug).lowercased()
        if lower.contains("orchestrator") {
            return appLocalized("多步编排模式，适合复杂串联任务")
        }
        if lower.contains("opus") || lower.contains("carbon") || lower.contains("ultra") {
            return appLocalized("最强，适合复杂的多步修改和创作")
        }
        if lower.contains("sonnet") || lower.contains("neon") || lower.contains("pro") {
            return appLocalized("主力模型，日常修改的首选")
        }
        if lower.contains("hydrogen") || lower.contains("flash") || lower.contains("haiku") || lower.contains("mini") {
            return appLocalized("更快，适合改字幕、调参数")
        }
        return appLocalized("均衡，适合常规修改")
    }

    var modelLabel: String {
        guard let provider else { return "" }
        guard let model = selectedCLIModel else { return provider.title }
        return effortLabel.isEmpty ? model.name : "\(model.name) · \(effortLabel)"
    }

    var effortLabel: String {
        guard let model = selectedCLIModel else { return appLocalized("模型") }
        let effort = cliEffort.isEmpty ? model.defaultEffort : cliEffort
        return effort.isEmpty ? "" : Self.effortName(effort)
    }

    static func effortName(_ effort: String) -> String {
        switch effort {
        case "minimal": appLocalized("极简")
        case "low": appLocalized("低")
        case "medium": appLocalized("中")
        case "high": appLocalized("高")
        case "xhigh": appLocalized("很高")
        case "max": appLocalized("最高")
        case "ultra": appLocalized("超高")
        default: effort
        }
    }

    func loadCodexModels() {
        guard !isLoadingCodexModels, AgentCLI.isInstalled("codex") else { return }
        isLoadingCodexModels = true
        codexModelsFailed = false
        Self.run("codex", ["debug", "models"]) { _, output in
            let data = Data(output.utf8)
            guard let start = output.firstIndex(of: "{"),
                  let json = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [String: Any]
                    ?? (try? JSONSerialization.jsonObject(with: data) as? [String: Any]),
                  let entries = json["models"] as? [[String: Any]] else {
                Task { @MainActor in
                    self.isLoadingCodexModels = false
                    self.codexModelsFailed = true
                }
                return
            }
            let models = entries
                .filter { ($0["visibility"] as? String) == "list" }
                .sorted { ($0["priority"] as? Int ?? 0) < ($1["priority"] as? Int ?? 0) }
                .compactMap { entry -> CodexModel? in
                    guard let slug = entry["slug"] as? String else { return nil }
                    let efforts = (entry["supported_reasoning_levels"] as? [[String: Any]] ?? []).compactMap { $0["effort"] as? String }
                    return CodexModel(
                        slug: slug,
                        name: entry["display_name"] as? String ?? slug,
                        summary: entry["description"] as? String ?? "",
                        efforts: efforts,
                        defaultEffort: entry["default_reasoning_level"] as? String ?? "medium"
                    )
                }
            Task { @MainActor in
                self.isLoadingCodexModels = false
                self.codexModelsFailed = models.isEmpty
                self.codexModels = models
                let chosen = UserDefaults.standard.bool(forKey: "agent.codex.modelChosen")
                if let first = models.first,
                   !chosen || !models.contains(where: { $0.slug == self.codexModel }) {
                    self.codexModel = first.slug
                    self.codexEffort = first.defaultEffort
                }
            }
        }
    }

    init() {
        let defaults = UserDefaults.standard
        provider = defaults.string(forKey: "agent.provider").flatMap(Provider.init(rawValue:))
        codexModel = defaults.string(forKey: "agent.codex.model") ?? ""
        codexEffort = defaults.string(forKey: "agent.codex.effort") ?? ""
        claudeModel = defaults.string(forKey: "agent.claude.model") ?? "sonnet"
        claudeEffort = defaults.string(forKey: "agent.claude.effort") ?? ""
        otherModel = defaults.dictionary(forKey: "agent.cli.model") as? [String: String] ?? [:]
        otherEffort = defaults.dictionary(forKey: "agent.cli.effort") as? [String: String] ?? [:]
        if let p = provider, !AgentCLI.isInstalled(p.executable) { provider = nil }
        AgentCLI.prewarm(Provider.allCases.map(\.executable))
        if provider == .codex { loadCodexModels() }
        if provider == .gemini { refreshAntigravityAccount() }
        for candidate in Provider.allCases where isAvailable(candidate) {
            if account(for: candidate) == .unknown { refreshAccount(candidate) }
        }
    }

    func isAvailable(_ candidate: Provider) -> Bool {
        AgentCLI.isInstalled(candidate.executable)
    }

    func refreshCodexAccount() {
        guard AgentCLI.isInstalled("codex") else { codexAccount = .unknown; return }
        codexAccount = .checking
        Self.run("codex", ["login", "status"]) { status, _ in
            Task { @MainActor in
                self.codexAccount = status == 0 ? .signedIn : .signedOut
                if status == 0 {
                    self.loadCodexModels()
                    let hadSignInCard = self.messages.contains { $0.action == .signIn }
                    self.messages.removeAll { $0.action == .signIn }
                    if hadSignInCard {
                        self.messages.append(Message(role: .activity, text: appLocalized("Codex 已登录，可以继续了")))
                    }
                }
            }
        }
    }

    func refreshClaudeAccount() {
        guard AgentCLI.isInstalled("claude") else { claudeAccount = .unknown; return }
        claudeAccount = .checking
        Self.run("claude", ["auth", "status"]) { status, output in
            let loggedIn = status == 0 && (output.contains("\"loggedIn\": true") || output.contains("\"loggedIn\":true"))
            Task { @MainActor in
                self.claudeAccount = loggedIn ? .signedIn : .signedOut
                if loggedIn { self.messages.removeAll { $0.action == .signIn } }
            }
        }
    }

    func signInToClaude() {
        guard let executable = AgentCLI.path(for: "claude") else { return }
        claudeAccount = .signingIn
        let quoted = executable.replacingOccurrences(of: "'", with: "'\\''")
        _ = AgentCLI.runInTerminal("'\(quoted)' auth login")
    }

    func signInToCodex() {
        guard let executable = AgentCLI.path(for: "codex") else { return }
        if let existing = codexLoginProcess, existing.isRunning {
            AgentProcessCancellation.request(existing)
        }
        codexAccount = .signingIn
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["login"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = AgentCLI.searchPath
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        do {
            try AgentCLICommand.start(task, mergesStandardError: true, consume: { _ in }, finished: { [weak self] _ in
                Task { @MainActor in
                    if self?.codexLoginProcess === task { self?.codexLoginProcess = nil }
                    self?.refreshCodexAccount()
                }
            })
            codexLoginProcess = task
        } catch {
            codexAccount = .signedOut
        }
    }

    nonisolated static func run(_ name: String, _ arguments: [String], timeout: TimeInterval? = 30,
                                        mergesStandardError: Bool = false,
                                        completion: @escaping @Sendable (Int32, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let executable = AgentCLI.path(for: name) else {
                completion(-1, String(format: appLocalized("没有找到 %@。"), name))
                return
            }
            let result = AgentCLICommand.run(executable, arguments, timeout: timeout, mergesStandardError: mergesStandardError)
            completion(result.status, result.output)
        }
    }

}
