import Foundation

/// Every external call follows the DogSC installation containing the MCP
/// executable. An in-app call can only follow its original editor session.
public enum AgentBridgeRoute: Sendable {
    case connected(AgentBridgeEndpoint)
    case stopped
    case needsRestart

    public struct Unavailable: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    @MainActor public static func resolve(
        method: String, arguments: [String], directory: URL = AgentBridgeEndpoint.directory,
        runningPID: @MainActor () throws -> Int32?, launch: @MainActor () async throws -> Int32,
        startupTimeout: Duration = .seconds(15)
    ) async throws -> Self {
        let application = AgentToolCatalog.applicationMethods.values.contains(method)
        guard arguments.isEmpty else {
            guard !application, let endpoint = AgentBridgeEndpoint.resolve(arguments: arguments, in: directory) else {
                throw Unavailable("发起本次对话的 DogSC 编辑器连接已失效。请停止操作，勿启动其他版本、切换连接或直接写工程文件。")
            }
            return .connected(endpoint)
        }
        let canLaunch = ["app.launch", "project.create", "project.open"].contains(method)
        let pid: Int32
        if let active = try runningPID() {
            pid = active
        } else if method == "app.status" {
            return .stopped
        } else if canLaunch {
            try Task.checkCancellation()
            pid = try await launch()
        } else {
            throw Unavailable("DogSC 未运行。需要使用时请先调用 app_launch。")
        }

        if !application {
            if let editor = AgentBridgeEndpoint.resolve(pid: pid, scope: .editor, in: directory) {
                return .connected(editor)
            }
            // Only these operations are meaningful on the empty import stage.
            guard ["media.import", "media.list", "project.summary", "timeline.get"].contains(method) else {
                throw Unavailable("当前没有就绪的编辑器。请先用 app_status 确认项目，空项目需先调用 media_import。")
            }
        }

        let deadline = ContinuousClock.now + startupTimeout
        repeat {
            try Task.checkCancellation()
            if let app = AgentBridgeEndpoint.resolve(pid: pid, scope: .application, in: directory) {
                return .connected(app)
            }
            guard canLaunch, ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(80))
        } while true
        if method == "app.status" { return .needsRestart }
        throw Unavailable("此版本的 DogSC 尚未连接项目服务。请确认已更新并重新打开此版本，勿切换到其他版本。")
    }
}
