import AppKit
import DogSCAgentProtocol

/// Resolve only our containing application. Never use a bundle-ID lookup as
/// the launch target: the user can have Dev and release installed together.
@MainActor
struct InstalledApplication {
    let url: URL
    let id: String

    init() throws {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", let identifier = Bundle(url: app)?.bundleIdentifier,
              ["cn.laogou.dogsc", "cn.laogou.dogsc.dev"].contains(identifier) else {
            throw AgentBridgeRoute.Unavailable("请使用 DogSC 安装的 dogsc-mcp 启动器。")
        }
        url = app
        id = identifier
    }

    private func matches(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.bundleIdentifier == id && app.bundleURL?.resolvingSymlinksInPath().path == url.path
    }

    func runningPID() throws -> Int32? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
        let candidates = running.filter(matches)
        if running.isEmpty { return nil }
        guard candidates.count == 1 else {
            throw AgentBridgeRoute.Unavailable("运行中的 DogSC 与此连接的安装路径不一致或存在多个实例。请先确认所需版本。")
        }
        return candidates[0].processIdentifier
    }

    func launch() async throws -> Int32 {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        guard matches(app) else {
            throw AgentBridgeRoute.Unavailable("无法确认打开的 DogSC 版本，已停止操作。")
        }
        return app.processIdentifier
    }
}
