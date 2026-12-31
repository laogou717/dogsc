import AppKit
import DogSCAgentProtocol
import Foundation

/// EDT-054: the in-app AI conversation backed by three first-class local coding
/// CLIs (Codex, Claude Code, Antigravity CLI), reaching DogSC through the
/// bundled `dogsc-mcp`. Every edit flows through AgentBridgeServer, which
/// reports progress into this conversation.
@MainActor
final class AgentChatModel: ObservableObject {
    static let shared = AgentChatModel()

    /// Three first-class local coding CLIs the user installed and signed in to
    /// themselves (DogSC only launches them and never handles credentials).
    /// Keep the `gemini` rawValue so existing preferences migrate cleanly.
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
        /// For the narrow AI switcher.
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

    /// Keep the persisted `gemini` provider ID so existing conversations and
    /// preferences migrate without losing their selected provider.

    /// Claude Code's model aliases (always the latest of each family).
    static let claudeModels: [CodexModel] = [
        CodexModel(slug: "opus", name: "Opus", summary: appLocalized("最强，适合复杂的多步修改和创作"),
                   efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
        CodexModel(slug: "sonnet", name: "Sonnet", summary: appLocalized("主力模型，日常修改的首选"),
                   efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium"),
        CodexModel(slug: "haiku", name: "Haiku", summary: appLocalized("更快，适合改字幕、调参数"),
                   efforts: ["low", "medium", "high"], defaultEffort: "low"),
    ]

    enum CodexAccount: Equatable { case unknown, checking, signedIn, signedOut, signingIn }

    /// One entry of a CLI's model catalog (`codex debug models`, `agy models`, or Claude aliases).
    struct CodexModel: Identifiable, Hashable {
        let slug: String
        let name: String
        let summary: String
        let efforts: [String]
        let defaultEffort: String
        /// Optional mapping from effort level to provider-specific model slug
        /// (used when a CLI exposes effort variants as separate model IDs).
        var variantSlugs: [String: String] = [:]
        var id: String { slug }

        func resolvedSlug(forEffort effort: String) -> String {
            guard !variantSlugs.isEmpty else { return slug }
            return variantSlugs[effort] ?? variantSlugs[defaultEffort] ?? slug
        }
    }

    /// EDT-060: a reference sent with a request — an image the AI looks at,
    /// or a text file whose contents it reads. Stored in the project's AI
    /// folder so the conversation keeps it.
    struct Attachment: Identifiable, Equatable, Codable, Sendable {
        enum Kind: String, Codable, Sendable { case image, text }
        var id = UUID()
        var kind: Kind
        var path: String
        var name: String
        /// Cached at attach time so SwiftUI never reads disk inside `body`.
        var byteSize: Int? = nil
        var lineCount: Int? = nil
    }

    /// One edit the AI made during a turn, shown as a row in the turn's
    /// step list. `time` lets the row move the playhead to the change.
    struct Step: Identifiable, Equatable, Codable, Sendable {
        var id = UUID()
        var title: String
        var detail: String? = nil
        var time: Double? = nil
        var done = true
        /// Preview frames the step produced, shown as thumbnails.
        var images: [String]? = nil
        /// Optional so saved conversations from earlier builds still decode.
        var method: String? = nil
        /// Output frame evidence and elapsed turn time are different clocks.
        var frameCount: Int? = nil
        var firstFrame: Double? = nil
        var lastFrame: Double? = nil
        /// A bridge-verified range, historical only. Do not copy arbitrary
        /// tool details or paths into follow-up prompts.
        var historicalRange: String? = nil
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
                ("查看了贴图库", "sticker.list"),
                ("查看了画面", "canvas.snapshot"),
                ("预览了动效画面", "html.preview"),
                ("查看了时间线", "timeline.inspect"),
            ]
            return legacy.first { title == $0.0 || title == appLocalized($0.0) }?.1
        }

        private static let readOnlyMethods: Set<String> = [
            "project.summary", "media.list", "sticker.list", "title.list", "title.read", "timeline.get", "timeline.inspect",
            "pointer.events", "subtitles.get", "settings.get", "app.help",
            "template.read", "audio.transcribe", "audio.analyzeEdits", "audio.previewCuts", "canvas.snapshot", "canvas.review", "html.preview",
        ]
    }

    /// What the running turn is doing right now, shown in the one live row
    /// at the bottom of the conversation.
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

    /// What a finished turn changed, line by line (`标题动画 · 新增 0:00–0:03`).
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
        /// "GPT-5.4 · 中 · 41 秒" under a reply.
        var meta: String? = nil
        /// The turn whose edits a result card can undo.
        var turn: UUID? = nil
        var reverted: Bool? = nil
        /// Structured marker so provider-switch history doesn't rely on localized string prefixes.
        var isProviderSwitch: Bool? = nil
        enum Interruption: String, Codable, Sendable { case stopped, superseded, failed }
        var interruption: Interruption? = nil
    }

    /// A past conversation of this project, newest first in the history list.
    struct ThreadSummary: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let date: Date
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "bmp"]
    static let textExtensions: Set<String> = ["txt", "md", "markdown", "srt", "vtt", "csv", "json"]
    static let maxAttachments = 6

    /// Attachments waiting to be sent with the next message.
    @Published private(set) var pendingAttachments: [Attachment] = []

    private var attachmentsFolder: URL? {
        guard let workspace = AgentBridgeServer.shared.workspaceURL else { return nil }
        let folder = workspace.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func computeAttachmentMetadata(url: URL, kind: Attachment.Kind) -> (byteSize: Int?, lineCount: Int?) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        guard kind == .text else { return (size, nil) }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return (size, nil) }
        let lines = max(1, content.split(separator: "\n", omittingEmptySubsequences: false).count)
        return (size, lines)
    }

    /// Copies dropped/picked images and text files into the AI folder.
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

    /// Saves a pasted picture (e.g. a screenshot) as PNG.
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

    /// Consume recognized attachments even at the limit, so an image's URL or
    /// fallback text cannot leak into the message or the monitor's paste action.
    @discardableResult
    func pasteAttachments(from pasteboard: NSPasteboard = .general) -> Bool {
        guard let content = AgentAttachmentPasteboard.read(pasteboard) else { return false }
        switch content {
        case let .files(urls): attach(urls)
        case let .image(image): attach(image: image)
        }
        return true
    }

    /// Text files inlined into the request, images described by path + name
    /// consistently across all three CLIs.
    private static func attachmentNote(_ attachments: [Attachment]) -> String {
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

    @Published private(set) var provider: Provider?
    private var lastDisconnectedProvider: Provider?
    @Published private(set) var messages: [Message] = [] {
        didSet {
            messagesRevision &+= 1
            saveConversationIfDue()
        }
    }
    private(set) var messagesRevision: UInt64 = 0
    /// Explicitly identifies the single assistant message currently receiving
    /// streamed tokens (so finished historical messages never flicker).
    @Published private(set) var streamingMessageID: UUID?
    private var lastStreamingSaveAt: CFAbsoluteTime = 0
    private var hasUnsavedStreamingEdits = false
    private var lastActivityPublishAt: CFAbsoluteTime = 0
    private var pendingLiveActivity: Activity?
    private var pendingActivityFlushTask: Task<Void, Never>?
    private let conversationPersistence = AgentConversationPersistence()
    private var historyRevision: UInt64 = 0
    private var conversationWorkspace: URL?
    private var conversationURL: URL?
    @Published private(set) var isRunning = false
    @Published private(set) var isStopping = false
    let work = AgentTurnProgress()
    private var activity: Activity? { work.activity }

    /// The trailing group shares the live row. Once the assistant speaks
    /// again or the turn ends, it stays at that exact place in the transcript.
    var liveSteps: Message? {
        guard isRunning, let last = messages.last, last.role == .steps, last.turn == turnID else { return nil }
        return last
    }
    /// Messages typed while a turn runs; sent when it ends (or at once when
    /// the user chooses to interrupt).
    struct QueuedMessage: Equatable {
        let text: String
        let attachments: [Attachment]
        var prepareSpeech = false
    }
    @Published private(set) var queued: [QueuedMessage] = []
    private var turnID: UUID?
    private var turnStepsMessage: UUID?
    @Published private(set) var threads: [ThreadSummary] = []
    @Published private(set) var codexAccount: CodexAccount = .unknown
    /// Empty uses Codex's default model for the signed-in account. DogSC runs
    /// Codex with its own settings, so a broken global config cannot break it.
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
    @Published private(set) var claudeAccount: CodexAccount = .unknown
    /// Model / effort chosen for Antigravity (empty = the CLI's default).
    @Published var otherModel: [String: String] = [:] {
        didSet { UserDefaults.standard.set(otherModel, forKey: "agent.cli.model") }
    }
    @Published var otherEffort: [String: String] = [:] {
        didSet { UserDefaults.standard.set(otherEffort, forKey: "agent.cli.effort") }
    }
    @Published private(set) var otherAccount: [String: CodexAccount] = [:]
    @Published private(set) var antigravityModels: [CodexModel] = []
    @Published private(set) var codexModels: [CodexModel] = []
    @Published private(set) var codexModelsFailed = false
    private var isLoadingCodexModels = false

    private var process: Process?
    private var codexLoginProcess: Process?
    private var antigravitySession: AntigravitySession?
    private var streamingFlushTask: Task<Void, Never>?
    private var pendingStreamTexts: [(key: String, value: String)] = []

    var selectedCodexModel: CodexModel? {
        codexModels.first { $0.slug == codexModel } ?? codexModels.first
    }

    var selectedClaudeModel: CodexModel {
        Self.claudeModels.first { $0.slug == claudeModel } ?? Self.claudeModels[1]
    }

    /// The model list and current choice for the connected CLI.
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

    /// Whether the connected CLI is signed in (for the dot on the model button).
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

    /// Listing the CLI's catalog checks its own saved login without sending
    /// a model prompt or copying credentials out of the system keychain.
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

    /// What the user is actually talking to, e.g. "GPT-5.4 · 中".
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

    /// Reads the models this Codex account can use, in Codex's own order.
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

    private init() {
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
        // Warm catalogs/accounts for installed providers so switching in the
        // model popover is instant instead of flashing "检查中…".
        for candidate in Provider.allCases where isAvailable(candidate) {
            if account(for: candidate) == .unknown { refreshAccount(candidate) }
        }
    }

    // MARK: Connection

    func isAvailable(_ candidate: Provider) -> Bool {
        AgentCLI.isInstalled(candidate.executable)
    }

    /// Asks the installed Codex whether it is signed in (`codex login status`).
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

    /// Asks the installed Claude Code whether it can run (`claude auth status`).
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

    /// Claude Code signs in inside its own terminal; DogSC opens Terminal
    /// with `claude auth login` and checks again when the user returns.
    func signInToClaude() {
        guard let executable = AgentCLI.path(for: "claude") else { return }
        claudeAccount = .signingIn
        let quoted = executable.replacingOccurrences(of: "'", with: "'\\''")
        _ = AgentCLI.runInTerminal("'\(quoted)' auth login")
    }

    /// Starts Codex's own sign-in, which opens the browser. Tracked so we
    /// cancel any earlier login process cleanly on retry or app quit.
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

    private nonisolated static func run(_ name: String, _ arguments: [String], timeout: TimeInterval? = 30,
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

    /// Installed CLIs that can take over this conversation right now.
    var switchableProviders: [Provider] {
        Provider.allCases.filter { isAvailable($0) }
    }

    /// Hands the open conversation to another AI. DogSC keeps the history and
    /// sends it with every turn, so the next message continues where this
    /// one left off — only the previous model's private reasoning stays behind.
    func switchProvider(to candidate: Provider) {
        guard candidate != provider, !isRunning else { return }
        connect(candidate)
    }

    private func recordProviderSwitchIfNeeded(from previous: Provider?, to candidate: Provider) {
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

    /// Collapses any run of consecutive trailing provider-switch notices into a
    /// single line updated in place, so switching AIs never spams the log.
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

    /// After a quota error: the same request again (preserving attachments), on another AI.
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

    /// Each project keeps its own conversation in its AI workspace.
    func loadConversation() {
        guard let workspace = AgentBridgeServer.shared.conversationRootURL,
              conversationWorkspace != workspace else { return }
        conversationWorkspace = workspace
        threads = []
        let latest = conversationPersistence.latest(in: workspace)
        open(latest.url, messages: latest.messages)
        refreshThreads()
    }

    /// End the outgoing turn while its bridge still points at its own store.
    /// Any subsequent CLI completion carries the retired turn ID.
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

    private func threadURL(_ id: String, in workspace: URL) -> URL {
        id == "conversation" ? workspace.appendingPathComponent("conversation.json")
            : workspace.appendingPathComponent("conversations", isDirectory: true).appendingPathComponent("\(id).json")
    }

    private func open(_ url: URL, messages list: [Message]) {
        closeIdleAntigravitySession()
        conversationURL = nil
        streamingMessageID = nil
        pendingAttachments = []
        queued = []
        messages = Self.groupingLegacyActivity(list)
        conversationURL = url
    }

    /// Earlier builds stored each edit as its own line; show a run of them
    /// as one step list like new turns, and collapse any consecutive
    /// provider-switch notices down to a single line.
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

    // Resolve relative links against the same directory the CLI used. Reading
    // a saved message must not create a workspace or change the active project.
    var fileLinkBase: URL? {
        guard let conversationWorkspace, let currentThreadID else { return nil }
        return AgentBridgeServer.workspace(for: currentThreadID, in: conversationWorkspace)
    }

    /// A retry or clear can replace the entire transcript without changing
    /// the history file. Appending messages and streaming text keep this stable.
    struct TranscriptID: Hashable {
        let conversation: URL?
        let firstMessage: UUID?
    }

    var transcriptID: TranscriptID {
        TranscriptID(conversation: conversationURL, firstMessage: messages.first?.id)
    }

    /// The title of a thread is its first request.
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

    /// Starts an empty thread; the current one stays in the history.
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

    private func saveConversationIfDue() {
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

    private func saveConversation() {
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

    /// Short, readable model names for the picker: one line of use each.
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

    /// Previous generations go under 旧版模型 in the picker.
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

    /// One line describing what the AI can see in the open project.
    var projectContext: [String] { AgentBridgeServer.shared.contextLabels() }

    /// Concise 3-line prompt for any external AI tool using stable Application Support paths.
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

    // MARK: Conversation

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

    /// The visible transcript keeps every step. For the next model turn,
    /// consecutive reads of the same kind only need one title and a count.
    static func promptHistory(_ source: ArraySlice<Message>) -> [Message] {
        let recent = source.reversed().lazy.compactMap { message -> Message? in
            if let interruption = message.interruption {
                let reason = switch interruption {
                case .stopped: "The user stopped this turn."
                case .superseded: "A newer request interrupted this turn. Follow the latest request."
                case .failed: "The previous turn ended with an error."
                }
                return Message(role: .assistant, text: "[\(reason) Some work may have been applied. Check the live timeline before resuming. Do not repeat completed edits or assume unfinished actions succeeded.]")
            }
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
                // Preserve the order of an unsuccessful attempt and its
                // eventual retry. Never fold them into one successful read.
                var summaries: [String] = [], completed: [String] = []
                func finishRun() {
                    guard !completed.isEmpty else { return }
                    summaries.append("[Done in DogSC: \(completed.joined(separator: " · "))]")
                    completed.removeAll(keepingCapacity: true)
                }
                for group in AgentStepGroup.collect(message.steps ?? []) {
                    guard let step = group.steps.first else { continue }
                    if step.done {
                        let title = group.isRepeatedRead ? "\(group.title) ×\(group.steps.count)" : group.title
                        let ranges = group.steps.compactMap(\.historicalRange).suffix(3)
                        completed.append(ranges.isEmpty ? title : "\(title) (then at \(ranges.joined(separator: ", ")))")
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
            case .result:
                let changes = (message.changes ?? []).prefix(16).map { "\($0.label) \($0.value)" }
                guard !changes.isEmpty else { return nil }
                return Message(role: .assistant, text: "[Applied during that turn: \(changes.joined(separator: " · ")). Times may have shifted.]")
            case .activity where message.isProviderSwitch == true || message.text.hasPrefix(appLocalized("已切换到")):
                return Message(role: .assistant, text: "[The conversation moved to another AI here; continue it.]")
            default:
                return nil
            }
        }.prefix(84)
        return Array(recent.reversed()).reduced()
    }

    private func startTurn(_ request: String, attachments: [Attachment], provider: Provider, prepareSpeech: Bool = false) {
        guard AgentBridgeServer.shared.externalCalls == 0 else {
            messages.append(Message(role: .user, text: request, attachments: attachments.isEmpty ? nil : attachments))
            messages.append(Message(role: .error, text: appLocalized("外部助手正在操作这个项目，请稍后重试。")))
            return
        }
        var history = Self.promptHistory(messages[...])
        if let resume = AgentBridgeServer.shared.editingContinuation(for: currentThreadID) {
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
            // The bridge owns call lifetimes. Preparatory audio can belong
            // to a real transcription call, so don't count its overlay twice.
            if event.phase == .resolved, event.method != "audio.prepare" {
                self.work.begin(event.call, method: event.method, detail: event.detail)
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

    private var textMessages: [String: UUID] = [:]

    private func applyPendingTexts() {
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

    private func requestStop(interrupting: Bool) {
        guard isRunning, !isStopping else { return }
        applyPendingTexts()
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

    /// Stops the running turn and sends the queued messages right away.
    /// What the turn already changed stays; the next turn sees it.
    func interruptWithQueued() {
        guard !isStopping, !queued.isEmpty else { return }
        guard isRunning else { sendQueued(); return }
        requestStop(interrupting: true)
    }

    func removeQueued(at index: Int) {
        guard queued.indices.contains(index) else { return }
        queued.remove(at: index)
    }

    private var interruptRequested = false
    private var stopRequested = false

    var needsTerminationWait: Bool {
        isRunning || antigravitySession?.process.isRunning == true || codexLoginProcess?.isRunning == true
    }

    private func closeIdleAntigravitySession() {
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

    private func sendQueued() {
        guard !queued.isEmpty, !isRunning, let provider else { return }
        let text = queued.map(\.text).joined(separator: "\n")
        let attachments = queued.flatMap(\.attachments)
        let prepareSpeech = queued.count == 1 && queued[0].prepareSpeech
        queued = []
        startTurn(text, attachments: attachments, provider: provider, prepareSpeech: prepareSpeech)
    }

    nonisolated private func postActivity(_ update: Activity, turn: UUID?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, acceptsOutput(from: turn) else { return }
            setLiveActivity(update)
        }
    }

    /// Only coalesce rapid public text deltas. Native tool receipts take
    /// precedence immediately and never wait for a provider's next chunk.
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

    /// Every edit of the running turn lands in one step list, placed after
    /// whatever the assistant has said so far.
    private func appendStep(_ received: Step) {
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

    private func acceptsOutput(from turn: UUID?) -> Bool {
        isRunning && !isStopping && turn != nil && turnID == turn
    }

    private func finish(reply: String?, error: String? = nil, action: Message.Action? = nil,
                        detail: String? = nil, turn expectedTurn: UUID? = nil, collectMedia: Bool = true) {
        guard isRunning, expectedTurn == nil || expectedTurn == turnID else { return }
        streamingFlushTask?.cancel()
        streamingFlushTask = nil
        pendingActivityFlushTask?.cancel()
        pendingActivityFlushTask = nil
        pendingLiveActivity = nil
        applyPendingTexts()
        textMessages.removeAll()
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
        if let error, !stopped {
            messages.append(Message(role: .error, text: error, action: action, detail: detail, interruption: .failed))
        }
        if stopped, !continues {
            messages.append(Message(role: .activity, text: appLocalized("已停止"), interruption: .stopped))
        }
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
            messages.append(Message(role: .activity, text: appLocalized("已打断，继续处理你的新消息"), interruption: .superseded))
        }
        if !queued.isEmpty, !stopped || continues {
            DispatchQueue.main.async { [weak self] in self?.sendQueued() }
        }
    }

    /// What the model is doing, from the tool it called.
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
        case "title_list": return appLocalized("正在查看标题库")
        case "title_read": return appLocalized("正在读取标题模板")
        case "title_create": return appLocalized("正在制作标题模板")
        case "title_place": return appLocalized("正在添加标题模板")
        case "sticker_list": return appLocalized("正在查看贴图库")
        case "image_download": return appLocalized("正在下载图片")
        case "media_import": return appLocalized("正在导入素材")
        case "template_read": return appLocalized("正在查看动效模板")
        case "audio_export": return appLocalized("正在导出音频")
        case "video_export", "video_export_status": return appLocalized("正在导出视频")
        case "video_export_cancel": return appLocalized("正在取消导出")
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

    /// Puts the project back to how it was before the turn's edits.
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

    /// Plays the programme from a time the AI changed.
    func preview(at time: Double) { AgentBridgeServer.shared.preview(at: time) }
    func locate(_ time: Double) { AgentBridgeServer.shared.locate(time) }

    /// Asks the same question again. The answer being redone and anything
    /// after it are replaced, so the retry is visible right where it was.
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

    // MARK: Prompt Building (Cached Static System Prompt + Dynamic User Prompt)

    /// Cached once at first read with YAML frontmatter stripped.
    private static let skillText: String = {
        guard let url = Bundle.main.url(forResource: "DogSC-Skill", withExtension: "md", subdirectory: "Agent"),
              var text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        if text.hasPrefix("---"),
           let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            text = String(text[end.upperBound...])
        }
        // Keep bootstrapping commands out of a document-bound conversation.
        if let start = text.range(of: "<!-- external-client -->"),
           let end = text.range(of: "<!-- /external-client -->", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    /// Strictly static system prompt per workspace so prompt caches (especially
    /// Anthropic's prefix cache) hit on every multi-turn request.
    private static func staticSystemBriefing(workspace: URL) -> String {
        """
        你是 DogSC（丝滑录屏）内置的剪辑助手。请在用户需求范围内调用 DogSC MCP 工具完成操作，并用用户的语言简短汇报你检查或修改的内容。
        多阶段任务在确认素材情况、完成关键修改或发现问题时，给用户一句简短的进展，说明已确认的结果和下一步。用作品中的对象或时间点说明，避免重复报数、输出内部推理或猜测进度。
        只操作发起本次对话的编辑器。若 DogSC 连接失效，停止并告知用户，不自行打开应用、改用其他连接或直接修改工程文件。
        交付已保存的本地文件时，用文件名作为 Markdown 链接文字，目标写真实的本地绝对路径，形如 [字幕.srt](</完整路径/字幕.srt>)。不要列出临时文件。
        本次对话的临时工作目录为：\(workspace.path)（用于存放临时脚本、转写或预览文件）。

        \(skillText)
        """
    }

    private static func historyBlock(_ history: [Message]) -> String {
        guard !history.isEmpty else { return "" }
        let lines = history.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text }
        return "Conversation so far:\n" + lines.joined(separator: "\n") + "\n\n"
    }

    private static func tomlQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    private static var mcpPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dogsc-mcp").path
    }

    // MARK: Codex

    // The CLI can expose Sound through deferred tools even when its plugin
    // skill is absent from the initial skills list. Keep config isolation.
    static let codexAudioBriefing = """
    当前使用 Codex。视频、动效和字幕需要生成新声音时，使用 OpenAI Sound（audiogen:generate-audio）。若工具未列出，搜索 connector_openai_audiogen 的 sound.generate_audio、sound.extend_audio 和 sound.get_audio_result。若技能未列出，可查找 Codex 已安装的官方 audiogen 插件中的 skills/generate-audio/SKILL.md。无法使用时说明缺口，继续独立的画面工作，勿改用本地合成。
    """

    private func runCodex(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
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
        // Images go to the model itself; `-` reads the prompt from stdin so large
        // histories and attachments never hit ARG_MAX.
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

    // MARK: Claude Code

    private func runClaude(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
        let runningTurn = turnID
        guard let executable else {
            finish(reply: nil, error: appLocalized("没有找到 Claude Code，请先安装。"))
            return
        }
        guard let workspace = AgentBridgeServer.shared.workspaceURL else {
            finish(reply: nil, error: appLocalized("项目还没有准备好，请稍后再试。"))
            return
        }
        // Turn-scoped MCP config prevents overlapping cleanup races.
        let suffix = runningTurn?.uuidString.prefix(8) ?? "turn"
        let config = workspace.appendingPathComponent(".dogsc-mcp-\(suffix).json")
        let configJSON: [String: Any] = ["mcpServers": ["dogsc": ["type": "stdio", "command": Self.mcpPath, "args": endpoint.arguments]]]
        do {
            try JSONSerialization.data(withJSONObject: configJSON).write(to: config, options: .atomic)
        } catch {
            finish(reply: nil, error: error.localizedDescription, turn: runningTurn)
            return
        }
        // Keep `--append-system-prompt` strictly static for Anthropic prompt caching;
        // put dynamic conversation history in the user prompt via stdin.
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

    // MARK: Antigravity CLI

    private func runAntigravity(endpoint: AgentBridgeEndpoint, executable: String?, request: String, attachments: [Attachment], history: [Message]) {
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
            if let resume = AgentBridgeServer.shared.editingContinuation(for: thread) {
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
                    // Coalesce token bursts at ~30Hz unless turn is finishing now.
                    if update.status != nil {
                        self.streamingFlushTask?.cancel()
                        self.streamingFlushTask = nil
                        self.applyPendingTexts()
                    } else if self.streamingFlushTask == nil {
                        self.streamingFlushTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .milliseconds(35))
                            guard let self, self.acceptsOutput(from: runningTurn) else { return }
                            self.streamingFlushTask = nil
                            self.applyPendingTexts()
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
                if !self.stopRequested { self.applyPendingTexts() }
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
                    // Only anchor on persisted non-error messages so an error card
                    // never invalidates the native session on reopen.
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

    // MARK: Error Classification

    private static func classifyCLIProblem(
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

    private static func cliProblem(in log: String, name: String) -> (message: String, action: Message.Action?)? {
        classifyCLIProblem(
            in: log.lowercased(),
            providerName: name,
            authTokens: ["authentication", "login", "401", "unauthorized", "not logged in", "not authenticated", "opening authentication page"],
            quotaTokens: ["quota", "rate limit", "429", "usage limit"],
            modelMatcher: { $0.contains("model") && ($0.contains("not found") || $0.contains("not available") || $0.contains("unknown")) }
        )
    }

    private static func claudeProblem(in log: String) -> (message: String, action: Message.Action?)? {
        classifyCLIProblem(
            in: log.lowercased(),
            providerName: "Claude Code",
            authTokens: ["not logged in", "please run /login", "invalid api key", "authentication", "401"],
            quotaTokens: ["usage limit", "rate limit", "429", "credit balance"],
            modelMatcher: { $0.contains("model") && ($0.contains("not found") || $0.contains("not available") || $0.contains("invalid")) }
        )
    }

    /// Turns Codex's error lines (never the whole log, which also contains
    /// tool output and numbers) into one sentence and the action that fixes it.
    private static func codexProblem(in log: String, model: String) -> (message: String, action: Message.Action?)? {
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

    private static func tail(_ log: String) -> String {
        log.split(separator: "\n").filter { !$0.contains("User request:") }.suffix(8).joined(separator: "\n")
    }
}

extension Array where Element == AgentChatModel.Message {
    /// The conversation as sent with each turn: the latest 24 messages in
    /// full, older ones shortened to a line each so a long thread (or one
    /// handed to another AI) still carries what was asked and done.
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
