import AppKit
import Foundation
import os

/// Resolves locally installed coding CLIs (`codex`, `claude`, `agy`), parses
/// their semantic versions, and provides one-click install / update actions.
enum AgentCLI {
    enum InstallMethod: String, Equatable, Sendable {
        case npm
        case homebrew
        case bundledApp
        case native
    }

    struct Installation: Equatable, Sendable {
        let path: String
        let version: String
        let method: InstallMethod
    }

    static var searchPath: String {
        let base = [
            "\(NSHomeDirectory())/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.npm-global/bin",
            "\(NSHomeDirectory())/.bun/bin",
            "\(NSHomeDirectory())/.volta/bin",
            "/usr/bin",
            "/bin",
        ]
        var seen = Set<String>()
        var result: [String] = []
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for dir in base + envPaths where !dir.isEmpty && seen.insert(dir).inserted {
            result.append(dir)
        }
        return result.joined(separator: ":")
    }

    /// Official Codex builds that ship inside OpenAI's desktop apps.
    private static let bundledCodex = [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex",
        "\(NSHomeDirectory())/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
    ]

    /// Only positive resolutions are cached so newly installed CLIs are picked
    /// up immediately without restarting DogSC.
    private static let cache = OSAllocatedUnfairLock(initialState: [String: Installation]())
    /// Short-TTL cache for `isInstalled` so SwiftUI rows/popovers do not stat
    /// 15+ PATH entries on every body evaluation.
    private static let availabilityCache = OSAllocatedUnfairLock(
        initialState: [String: (installed: Bool, checkedAt: CFAbsoluteTime)]()
    )
    private static let availabilityTTL: CFAbsoluteTime = 2.0

    static func path(for name: String) -> String? { resolve(name)?.path }

    static func cachedInstallation(for name: String) -> Installation? {
        cache.withLock { $0[name] }
    }

    static func invalidateCache(for name: String? = nil) {
        cache.withLock {
            if let name { $0[name] = nil }
            else { $0.removeAll() }
        }
        availabilityCache.withLock {
            if let name { $0[name] = nil }
            else { $0.removeAll() }
        }
    }

    /// Cheap check for views: is any copy on disk? Never runs the tool, so it
    /// is safe inside SwiftUI updates. Uses a short TTL so repeated SwiftUI
    /// body evaluations avoid hitting `stat()` across every PATH directory.
    static func isInstalled(_ name: String) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if let entry = availabilityCache.withLock({ $0[name] }),
           now - entry.checkedAt < availabilityTTL {
            return entry.installed
        }
        let installed: Bool
        if let hit = cache.withLock({ $0[name] }),
           FileManager.default.isExecutableFile(atPath: hit.path) {
            installed = true
        } else {
            installed = candidates(for: name).contains { FileManager.default.isExecutableFile(atPath: $0) }
        }
        availabilityCache.withLock { $0[name] = (installed, now) }
        return installed
    }

    /// Finds every CLI's newest copy off the main thread.
    static func prewarm(_ names: [String]) {
        DispatchQueue.global(qos: .utility).async {
            for name in names { _ = resolve(name) }
        }
    }

    private static func candidates(for name: String) -> [String] {
        var list = searchPath.split(separator: ":").map { "\($0)/\(name)" }
        if name == "codex" { list += bundledCodex }
        return list
    }

    static func resolvedPath(for name: String) async -> String? {
        await resolved(for: name)?.path
    }

    static func resolved(for name: String, forceRefresh: Bool = false) async -> Installation? {
        await Task.detached(priority: .userInitiated) {
            resolve(name, forceRefresh: forceRefresh)
        }.value
    }

    /// Several copies of a CLI can be installed (npm, Homebrew, inside an app).
    /// Always pick the newest version found.
    static func resolve(_ name: String, forceRefresh: Bool = false) -> Installation? {
        if !forceRefresh, let hit = cache.withLock({ $0[name] }),
           FileManager.default.isExecutableFile(atPath: hit.path) {
            return hit
        }
        var seen = Set<String>()
        let found = candidates(for: name)
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
            .filter { seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted }
            .compactMap { path -> Installation? in
                guard let version = versionString(of: path) else { return nil }
                return Installation(path: path, version: version, method: detectMethod(for: path))
            }
            .max { compare($0.version, $1.version) }
        cache.withLock { $0[name] = found }
        return found
    }

    private static func detectMethod(for path: String) -> InstallMethod {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if resolved.contains("/node_modules/") || resolved.contains("/.npm") || resolved.contains("/.volta/") || resolved.contains("/.bun/") {
            return .npm
        }
        if resolved.contains("/Cellar/") || resolved.contains("/Caskroom/") || resolved.hasPrefix("/opt/homebrew/") {
            return .homebrew
        }
        if resolved.hasPrefix("/Applications/") || resolved.contains(".app/Contents/") {
            return .bundledApp
        }
        return .native
    }

    private static func versionString(of path: String) -> String? {
        let (status, text) = AgentCLICommand.run(path, ["--version"], timeout: 10, mergesStandardError: true)
        guard status == 0 else { return nil }
        return extractSemver(from: text)
    }

    /// Extracts the first `major.minor[.patch]` semantic version from CLI output,
    /// handling formats like `codex-cli 0.167.0`, `2.1.322 (Claude Code)`, `1.5.25`.
    static func extractSemver(from text: String) -> String? {
        guard let range = text.range(of: #"\d+\.\d+(?:\.\d+)?"#, options: .regularExpression) else {
            return nil
        }
        return String(text[range])
    }

    /// Returns true when `lhs` is strictly older than `rhs` (`major.minor.patch`).
    static func compare(_ lhs: String, _ rhs: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let core = extractSemver(from: v) ?? v
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    // MARK: Install / Update Commands

    enum ActionPlan: Equatable, Sendable {
        case shell(command: String, summary: String)
        case openURL(URL)
    }

    static func installPlan(for executable: String) -> ActionPlan {
        switch executable {
        case "codex":
            if isInstalled("npm") {
                return .shell(command: "npm install -g @openai/codex@latest", summary: "安装 Codex")
            }
            if isInstalled("brew") {
                return .shell(command: "brew install --cask codex", summary: "安装 Codex")
            }
            return .openURL(URL(string: "https://openai.com/codex/")!)
        case "claude":
            return .shell(command: "curl -fsSL https://claude.ai/install.sh | bash", summary: "安装 Claude Code")
        case "agy":
            return .openURL(URL(string: "https://antigravity.google/download")!)
        default:
            return .openURL(URL(string: "https://dogsc.app")!)
        }
    }

    static func updatePlan(for executable: String, method: InstallMethod?) -> ActionPlan {
        switch executable {
        case "codex":
            if method == .homebrew, isInstalled("brew") {
                return .shell(command: "brew upgrade --cask codex", summary: "更新 Codex")
            }
            if isInstalled("npm") {
                return .shell(command: "npm install -g @openai/codex@latest", summary: "更新 Codex")
            }
            if isInstalled("brew") {
                return .shell(command: "brew upgrade --cask codex", summary: "更新 Codex")
            }
            return .openURL(URL(string: "https://openai.com/codex/")!)
        case "claude":
            switch method {
            case .npm where isInstalled("npm"):
                return .shell(command: "npm install -g @anthropic-ai/claude-code@latest", summary: "更新 Claude Code")
            case .homebrew where isInstalled("brew"):
                return .shell(command: "brew upgrade --cask claude-code", summary: "更新 Claude Code")
            default:
                return .shell(command: "claude update", summary: "更新 Claude Code")
            }
        case "agy":
            return .shell(command: "agy update", summary: "更新 Antigravity CLI")
        default:
            return installPlan(for: executable)
        }
    }

    static func latestVersionEndpoint(for executable: String) -> URL? {
        switch executable {
        case "codex":
            return URL(string: "https://registry.npmjs.org/@openai/codex/latest")
        case "claude":
            return URL(string: "https://registry.npmjs.org/@anthropic-ai/claude-code/latest")
        default:
            return nil
        }
    }

    /// Strips ANSI escape sequences and carriage returns from CLI progress output.
    static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Runs a shell command in Terminal.app (used for interactive CLI sign-in
    /// flows like `claude auth login` and `agy auth login`). Falls back to
    /// copying the command when macOS denies Terminal automation.
    @MainActor
    static func runInTerminal(_ command: String) -> String? {
        let pathPrefix = "export PATH=\"\(searchPath):$PATH\""
        let doneMessage = appLocalized("完成后切回 DogSC 即可自动识别。")
        let fullCommand = "\(pathPrefix); \(command); echo ''; echo '\(doneMessage.replacingOccurrences(of: "'", with: "'\\''"))'"
        let escaped = fullCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var errorInfo: NSDictionary?
        if let script = NSAppleScript(source: source) {
            script.executeAndReturnError(&errorInfo)
        }
        if errorInfo != nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            return appLocalized("无法自动打开终端，已复制命令到剪贴板，请在终端粘贴运行。")
        }
        return nil
    }

    /// Executes an install/update shell command directly in-app with no Terminal
    /// window required, streaming cleaned single-line progress updates through
    /// `AgentCLICommand`'s race-free serial reader.
    static func runShellCommand(
        _ command: String,
        timeout: TimeInterval = 180,
        onLine: @escaping @Sendable (String) -> Void
    ) async -> (status: Int32, lastLine: String) {
        await withCheckedContinuation { continuation in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/zsh")
            task.arguments = ["-lc", command]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = searchPath
            env["TERM"] = "dumb"
            env["NO_COLOR"] = "1"
            task.environment = env
            task.standardInput = FileHandle.nullDevice

            let state = OSAllocatedUnfairLock(initialState: (buffer: Data(), lastLine: "", finished: false))
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                AgentProcessCancellation.request(task)
            }

            let finishOnce: @Sendable (Int32) -> Void = { code in
                timer.cancel()
                let result: (shouldResume: Bool, lastLine: String) = state.withLock { s in
                    guard !s.finished else { return (false, s.lastLine) }
                    s.finished = true
                    if !s.buffer.isEmpty {
                        let tail = String(decoding: s.buffer, as: UTF8.self)
                        let cleaned = stripANSI(tail).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { s.lastLine = cleaned }
                        s.buffer.removeAll()
                    }
                    return (true, s.lastLine)
                }
                if result.shouldResume {
                    continuation.resume(returning: (code, result.lastLine))
                }
            }

            do {
                try AgentCLICommand.start(task, mergesStandardError: true, consume: { chunk in
                    let latestLine: String? = state.withLock { s in
                        s.buffer.append(chunk)
                        guard let raw = String(data: s.buffer, encoding: .utf8) else { return nil }
                        let normalized = stripANSI(raw)
                        var parts = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                        let remainder = parts.popLast() ?? ""
                        s.buffer = Data(remainder.utf8)
                        var latest: String?
                        for part in parts {
                            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                s.lastLine = trimmed
                                latest = trimmed
                            }
                        }
                        return latest
                    }
                    if let latestLine { onLine(latestLine) }
                }, finished: { process in
                    finishOnce(process.terminationStatus)
                })
                timer.resume()
            } catch {
                state.withLock { $0.lastLine = error.localizedDescription }
                finishOnce(-1)
            }
        }
    }
}

/// Tracks installed CLI versions, remote latest versions, and live in-app
/// install/update progress for Settings and the AI panel.
@MainActor
final class AgentCLIStatusStore: ObservableObject {
    static let shared = AgentCLIStatusStore()

    struct Info: Equatable {
        var installation: AgentCLI.Installation?
        var latestVersion: String?
        var verifiedUpToDate = false

        var isInstalled: Bool { installation != nil }
        var installedVersion: String? { installation?.version }
        var hasUpdate: Bool {
            guard let installed = installedVersion, let latest = latestVersion else { return false }
            return AgentCLI.compare(installed, latest)
        }
    }

    enum ActionState: Equatable {
        case idle
        case running(label: String, progress: String?)
        case completed(message: String)
        case failed(message: String, command: String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    @Published private(set) var items: [String: Info] = [:]
    @Published private(set) var actionStates: [String: ActionState] = [:]
    @Published private(set) var isCheckingUpdates = false
    @Published private(set) var lastCheckedAt: Date?
    @Published var statusNotice: String?

    private static let managedExecutables = ["codex", "claude", "agy"]
    private var refreshTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var completionTasks: [String: Task<Void, Never>] = [:]

    func info(for executable: String) -> Info {
        items[executable] ?? Info(installation: AgentCLI.cachedInstallation(for: executable), latestVersion: nil)
    }

    func actionState(for executable: String) -> ActionState {
        actionStates[executable] ?? .idle
    }

    /// Refreshes local installations (and optionally queries remote registries
    /// when `checkRemote` is true or the cache is older than 30 minutes).
    func refresh(forceLocal: Bool = false, checkRemote: Bool = false, userInitiated: Bool = false) {
        let shouldCheckRemote = checkRemote || lastCheckedAt == nil || Date().timeIntervalSince(lastCheckedAt ?? .distantPast) > 1800
        if forceLocal {
            for name in Self.managedExecutables { AgentCLI.invalidateCache(for: name) }
        }
        if userInitiated {
            for name in Self.managedExecutables {
                items[name]?.verifiedUpToDate = false
            }
        }
        refreshTask?.cancel()
        if shouldCheckRemote { isCheckingUpdates = true }

        refreshTask = Task { [weak self] in
            let localResults = await withTaskGroup(of: (String, AgentCLI.Installation?).self) { group in
                for name in Self.managedExecutables {
                    group.addTask { (name, await AgentCLI.resolved(for: name, forceRefresh: forceLocal)) }
                }
                var out: [String: AgentCLI.Installation?] = [:]
                for await (name, install) in group { out[name] = install }
                return out
            }
            guard !Task.isCancelled, let self else { return }
            for name in Self.managedExecutables {
                var current = self.items[name] ?? Info()
                current.installation = localResults[name] ?? nil
                self.items[name] = current
            }

            guard shouldCheckRemote else {
                self.isCheckingUpdates = false
                return
            }

            let remoteResults = await withTaskGroup(of: (String, String?).self) { group in
                for name in Self.managedExecutables {
                    guard let url = AgentCLI.latestVersionEndpoint(for: name) else { continue }
                    group.addTask { (name, await Self.fetchLatestNPMVersion(from: url)) }
                }
                var out: [String: String?] = [:]
                for await (name, version) in group { out[name] = version }
                return out
            }
            guard !Task.isCancelled else { return }
            var receivedAnyRemote = false
            for (name, version) in remoteResults {
                guard let version else { continue }
                receivedAnyRemote = true
                var current = self.items[name] ?? Info()
                current.latestVersion = version
                self.items[name] = current
            }
            self.lastCheckedAt = Date()
            self.isCheckingUpdates = false

            if userInitiated {
                let pendingUpdates: [String] = Self.managedExecutables.compactMap { name in
                    let info = self.info(for: name)
                    guard info.hasUpdate, let latest = info.latestVersion else { return nil }
                    let displayName = AgentChatModel.Provider.allCases.first(where: { $0.executable == name })?.title ?? name
                    return "\(displayName) v\(latest)"
                }
                if !pendingUpdates.isEmpty {
                    self.showNotice(String(format: appLocalized("发现新版本：%@"), pendingUpdates.joined(separator: "、")))
                } else if receivedAnyRemote {
                    self.showNotice(appLocalized("已检查完成，当前可检测的 CLI 均为最新版本"))
                } else {
                    self.showNotice(appLocalized("版本检查失败，请检查网络连接后重试"))
                }
            }
        }
    }

    func install(_ executable: String) {
        execute(AgentCLI.installPlan(for: executable), for: executable, isUpdate: false)
    }

    func update(_ executable: String) {
        let method = info(for: executable).installation?.method
        execute(AgentCLI.updatePlan(for: executable, method: method), for: executable, isUpdate: true)
    }

    func copyCommand(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        showNotice(appLocalized("已复制命令到剪贴板，可在终端粘贴运行。"))
    }

    static func outcomeSummary(
        isUpdate: Bool,
        previousVersion: String?,
        currentVersion: String?,
        displayName: String
    ) -> (rowDetail: String, notice: String) {
        if isUpdate {
            if let currentVersion, let previousVersion, !AgentCLI.compare(previousVersion, currentVersion) {
                return (
                    String(format: appLocalized("v%@ · 已是最新版本"), currentVersion),
                    String(format: appLocalized("%@ 已是最新版本 v%@"), displayName, currentVersion)
                )
            }
            if let currentVersion {
                return (
                    String(format: appLocalized("已更新至 v%@"), currentVersion),
                    String(format: appLocalized("%@ 已更新至 v%@"), displayName, currentVersion)
                )
            }
            return (
                appLocalized("更新完成"),
                String(format: appLocalized("%@ 更新完成"), displayName)
            )
        } else {
            if let currentVersion {
                return (
                    String(format: appLocalized("已安装 v%@"), currentVersion),
                    String(format: appLocalized("%@ 已安装 v%@"), displayName, currentVersion)
                )
            }
            return (
                appLocalized("安装完成"),
                String(format: appLocalized("%@ 安装完成"), displayName)
            )
        }
    }

    private func execute(_ plan: AgentCLI.ActionPlan, for executable: String, isUpdate: Bool) {
        guard !actionState(for: executable).isRunning else { return }
        switch plan {
        case .openURL(let url):
            NSWorkspace.shared.open(url)
        case .shell(let command, _):
            let previousVersion = info(for: executable).installedVersion
            let isBlindCheck = isUpdate && !info(for: executable).hasUpdate && AgentCLI.latestVersionEndpoint(for: executable) == nil
            let label = appLocalized(isBlindCheck ? "检查中" : (isUpdate ? "更新中" : "安装中"))
            completionTasks[executable]?.cancel()
            actionStates[executable] = .running(label: label, progress: nil)
            Task { @MainActor [weak self] in
                guard let store = self else { return }
                let result = await AgentCLI.runShellCommand(command) { [weak store] line in
                    Task { @MainActor [weak store] in
                        guard let store, case .running(let currentLabel, _) = store.actionStates[executable] else { return }
                        store.actionStates[executable] = .running(label: currentLabel, progress: line)
                    }
                }
                AgentCLI.invalidateCache(for: executable)
                let refreshed = await AgentCLI.resolved(for: executable, forceRefresh: true)
                var current = store.items[executable] ?? Info()
                current.installation = refreshed
                if result.status == 0, refreshed != nil {
                    current.verifiedUpToDate = true
                }
                if let latest = current.latestVersion, let installed = refreshed?.version,
                   !AgentCLI.compare(installed, latest) {
                    current.latestVersion = installed
                }
                store.items[executable] = current

                if result.status == 0 {
                    let displayName = AgentChatModel.Provider.allCases
                        .first(where: { $0.executable == executable })?.title ?? executable
                    let outcome = Self.outcomeSummary(
                        isUpdate: isUpdate,
                        previousVersion: previousVersion,
                        currentVersion: refreshed?.version,
                        displayName: displayName
                    )
                    store.actionStates[executable] = .completed(message: outcome.rowDetail)
                    store.showNotice(outcome.notice)
                    store.scheduleCompletionReset(for: executable)
                    if let provider = AgentChatModel.Provider.allCases.first(where: { $0.executable == executable }) {
                        AgentChatModel.shared.refreshAccount(provider)
                    }
                    AgentIntegrations.shared.refresh()
                } else {
                    let detail = result.lastLine.isEmpty
                        ? appLocalized("执行失败，可复制命令在终端查看详情")
                        : result.lastLine
                    store.actionStates[executable] = .failed(message: detail, command: command)
                }
            }
        }
    }

    private func scheduleCompletionReset(for executable: String) {
        completionTasks[executable]?.cancel()
        completionTasks[executable] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self else { return }
            if case .completed = self.actionStates[executable] {
                self.actionStates[executable] = .idle
            }
        }
    }

    private func showNotice(_ message: String) {
        statusNotice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.statusNotice = nil
        }
    }

    nonisolated private static func fetchLatestNPMVersion(from url: URL) async -> String? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["version"] as? String else {
            return nil
        }
        return AgentCLI.extractSemver(from: raw)
    }
}
