import AppKit
import Foundation

/// Lets external AIs (Claude Code, Codex, Antigravity CLI, OpenCode) edit the
/// open DogSC project: one click registers the "dogsc" MCP server in that
/// tool's user config and installs the dogsc-editor skill files.
///
/// Everything points at stable paths under Application Support, refreshed on
/// every launch, so moving or updating DogSC never breaks a connection and
/// installed skills never go stale.
@MainActor
final class AgentIntegrations: ObservableObject {
    static let shared = AgentIntegrations()

    enum Target: String, CaseIterable, Identifiable {
        case claude, codex, gemini, opencode
        var id: String { rawValue }

        var title: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .gemini: "Antigravity CLI"
            case .opencode: "OpenCode"
            }
        }

        var executable: String {
            switch self {
            case .claude: "claude"
            case .codex: "codex"
            case .gemini: "agy"
            case .opencode: "opencode"
            }
        }

        /// Where this tool reads user skills; nil when it has none (the MCP
        /// server's own instructions still carry the guide).
        var skillFolder: URL? {
            let home = FileManager.default.homeDirectoryForCurrentUser
            switch self {
            case .claude: return home.appendingPathComponent(".claude/skills/dogsc-editor", isDirectory: true)
            case .codex: return home.appendingPathComponent(".codex/skills/dogsc-editor", isDirectory: true)
            case .gemini: return home.appendingPathComponent(".gemini/antigravity-cli/skills/dogsc-editor", isDirectory: true)
            case .opencode: return nil
            }
        }

        var isInstalled: Bool {
            AgentCLI.isInstalled(executable)
        }
    }

    enum State: Equatable { case notInstalled, disconnected, outdated, connected, working, failed(String) }

    @Published private(set) var states: [Target: State] = [:]

    // MARK: Stable files

    nonisolated static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DogSC", isDirectory: true)
    }

    /// A launcher that always runs the dogsc-mcp of the DogSC opened last.
    nonisolated static var mcpLauncher: URL { supportFolder.appendingPathComponent("bin/dogsc-mcp") }

    /// Stable skill directory under Application Support, referenced by copyable
    /// instructions so external AIs never point inside a transient `.app` path.
    nonisolated static var stableSkillFolder: URL {
        supportFolder.appendingPathComponent("skills/dogsc-editor", isDirectory: true)
    }

    nonisolated static var stableSkillFile: URL {
        stableSkillFolder.appendingPathComponent("SKILL.md")
    }

    nonisolated static var mcpConfigJSON: String {
        let escaped = mcpLauncher.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "dogsc": {
              "command": "\(escaped)",
              "args": []
            }
          }
        }
        """
    }

    private static var bundledMCP: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dogsc-mcp").path
    }

    nonisolated static var bundledSkill: URL? {
        Bundle.main.url(forResource: "DogSC-Skill", withExtension: "md", subdirectory: "Agent")
    }

    /// Bundled skill files mapped to their destination filename inside a skill folder.
    nonisolated static var bundledSkillFiles: [(source: URL, destinationName: String)] {
        let names: [(resource: String, dest: String)] = [
            ("DogSC-Skill", "SKILL.md"),
            ("Skill-SpeechCut", "Skill-SpeechCut.md"),
            ("Skill-Subtitles", "Skill-Subtitles.md"),
            ("Skill-MotionPackaging", "Skill-MotionPackaging.md"),
        ]
        return names.compactMap { item in
            guard let url = Bundle.main.url(forResource: item.resource, withExtension: "md", subdirectory: "Agent") else {
                return nil
            }
            return (url, item.dest)
        }
    }

    /// Call once at launch: refresh the launcher (only when this bundle ships
    /// `dogsc-mcp`), refresh the stable skill folder, and update every already-
    /// installed external CLI skill folder. All filesystem and config I/O runs
    /// off the main actor so cold launch never stalls waiting on disk/TOML/JSON.
    func refreshStableFiles() {
        let bundledMCP = Self.bundledMCP
        let files = Self.bundledSkillFiles
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.isExecutableFile(atPath: bundledMCP) {
                let launcher = Self.mcpLauncher
                try? fm.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
                let quoted = bundledMCP.replacingOccurrences(of: "'", with: "'\\''")
                let script = "#!/bin/sh\n# Written by DogSC at launch; runs the DogSC opened most recently.\nexec '\(quoted)' \"$@\"\n"
                if (try? String(contentsOf: launcher, encoding: .utf8)) != script {
                    try? script.write(to: launcher, atomically: true, encoding: .utf8)
                }
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
            }

            if !files.isEmpty {
                Self.syncSkillFiles(files, to: Self.stableSkillFolder)
                for target in Target.allCases {
                    guard let folder = target.skillFolder else { continue }
                    let mainFile = folder.appendingPathComponent("SKILL.md")
                    if fm.fileExists(atPath: mainFile.path) {
                        Self.syncSkillFiles(files, to: folder)
                    }
                }
            }
            var snapshot: [Target: State] = [:]
            for target in Target.allCases {
                snapshot[target] = Self.evaluateState(target)
            }
            await MainActor.run {
                for (target, state) in snapshot where self.states[target] != .working {
                    self.states[target] = state
                }
            }
        }
    }

    nonisolated private static func syncSkillFiles(_ files: [(source: URL, destinationName: String)], to folder: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for item in files {
            guard let data = try? Data(contentsOf: item.source) else { continue }
            let dest = folder.appendingPathComponent(item.destinationName)
            if (try? Data(contentsOf: dest)) != data {
                try? data.write(to: dest, options: .atomic)
            }
        }
    }

    // MARK: State

    func refresh() {
        for target in Target.allCases where states[target] != .working {
            states[target] = Self.evaluateState(target)
        }
    }

    func state(_ target: Target) -> State { states[target] ?? Self.evaluateState(target) }

    nonisolated private static func evaluateState(_ target: Target) -> State {
        guard target.isInstalled else { return .notInstalled }
        guard let command = registeredCommand(target) else { return .disconnected }
        let skillOK = target.skillFolder.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("SKILL.md").path)
        } ?? true
        return command == mcpLauncher.path && skillOK ? .connected : .outdated
    }

    nonisolated private static func jsonConfigLocation(for target: Target) -> (path: String, rootKey: String)? {
        switch target {
        case .claude: return (".claude.json", "mcpServers")
        case .gemini: return (".gemini/config/mcp_config.json", "mcpServers")
        case .opencode: return (".config/opencode/opencode.json", "mcp")
        case .codex: return nil
        }
    }

    /// The command the tool will start for "dogsc", read from its config.
    nonisolated private static func registeredCommand(_ target: Target) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let loc = Self.jsonConfigLocation(for: target) {
            let root = (try? Data(contentsOf: home.appendingPathComponent(loc.path)))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let entry = (root?[loc.rootKey] as? [String: Any])?["dogsc"] as? [String: Any]
            return target == .opencode
                ? (entry?["command"] as? [String])?.first
                : entry?["command"] as? String
        }
        guard target == .codex,
              let text = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8),
              let header = text.range(of: "[mcp_servers.dogsc]") else { return nil }
        let rest = text[header.upperBound...]
        let table = rest.range(of: "\n[").map { rest[..<$0.lowerBound] } ?? rest
        for line in table.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("command"), let q1 = trimmed.firstIndex(of: "\""),
               let q2 = trimmed.lastIndex(of: "\""), q1 < q2 {
                return String(trimmed[trimmed.index(after: q1)..<q2])
            }
        }
        return ""
    }

    // MARK: Connect / disconnect

    func connect(_ target: Target) {
        guard states[target] != .working else { return }
        states[target] = .working
        let launcher = Self.mcpLauncher.path
        Task.detached(priority: .userInitiated) {
            let error = Self.register(target, command: launcher)
            if error == nil { Self.installSkill(target) }
            let nextState = error.map { State.failed($0) } ?? Self.evaluateState(target)
            await MainActor.run {
                self.states[target] = nextState
            }
        }
    }

    func disconnect(_ target: Target) {
        guard states[target] != .working else { return }
        states[target] = .working
        Task.detached(priority: .userInitiated) {
            Self.unregister(target)
            if let folder = target.skillFolder { try? FileManager.default.removeItem(at: folder) }
            let nextState = Self.evaluateState(target)
            await MainActor.run { self.states[target] = nextState }
        }
    }

    nonisolated private static func installSkill(_ target: Target) {
        guard let folder = target.skillFolder else { return }
        let files = bundledSkillFiles
        guard !files.isEmpty else { return }
        syncSkillFiles(files, to: folder)
    }

    /// Returns an error message, or nil on success.
    nonisolated private static func register(_ target: Target, command: String) -> String? {
        switch target {
        case .claude:
            _ = runCLI("claude", ["mcp", "remove", "-s", "user", "dogsc"])
            return runCLI("claude", ["mcp", "add", "-s", "user", "dogsc", "--", command])
        case .codex:
            _ = runCLI("codex", ["mcp", "remove", "dogsc"])
            if let error = runCLI("codex", ["mcp", "add", "dogsc", "--", command]) { return error }
            // Rendering a motion or transcribing can outlast Codex's 60 s default.
            let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
            if var text = try? String(contentsOf: config, encoding: .utf8),
               let header = text.range(of: "[mcp_servers.dogsc]\n") {
                let rest = text[header.upperBound...]
                let table = rest.range(of: "\n[").map { rest[..<$0.lowerBound] } ?? rest
                if !table.contains("tool_timeout_sec") {
                    text.insert(contentsOf: "tool_timeout_sec = 900\n", at: header.upperBound)
                    try? text.write(to: config, atomically: true, encoding: .utf8)
                }
            }
            return nil
        case .gemini, .opencode:
            guard let loc = jsonConfigLocation(for: target) else { return nil }
            let entry: [String: Any] = switch target {
            case .gemini: ["command": command, "args": [] as [String], "timeoutSeconds": 900]
            case .opencode: ["type": "local", "command": [command], "enabled": true, "timeout": 900_000]
            default: [:]
            }
            return editJSON(loc.path) { root in
                var servers = root[loc.rootKey] as? [String: Any] ?? [:]
                servers["dogsc"] = entry
                root[loc.rootKey] = servers
            }
        }
    }

    nonisolated private static func unregister(_ target: Target) {
        switch target {
        case .claude: _ = runCLI("claude", ["mcp", "remove", "-s", "user", "dogsc"])
        case .codex: _ = runCLI("codex", ["mcp", "remove", "dogsc"])
        case .gemini, .opencode:
            guard let loc = jsonConfigLocation(for: target) else { return }
            _ = editJSON(loc.path) { root in
                var servers = root[loc.rootKey] as? [String: Any] ?? [:]
                servers["dogsc"] = nil
                root[loc.rootKey] = servers
            }
        }
    }

    // MARK: Helpers

    nonisolated private static func editJSON(_ relativePath: String, _ change: (inout [String: Any]) -> Void) -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relativePath)
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return String(format: appLocalized("无法读取 %@，请检查这个文件的格式。"), url.path)
            }
            root = parsed
        }
        change(&root)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Runs a tool's own `mcp` command; returns its message on failure.
    nonisolated private static func runCLI(_ name: String, _ arguments: [String]) -> String? {
        guard let path = AgentCLI.path(for: name) else {
            return String(format: appLocalized("没有找到 %@。"), name)
        }
        let result = AgentCLICommand.run(path, arguments, timeout: 60, mergesStandardError: true)
        return result.status == 0 ? nil : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
