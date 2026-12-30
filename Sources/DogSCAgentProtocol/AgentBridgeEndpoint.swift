import Darwin
import Foundation

/// Only external clients discover the active editor through the shared file.
/// A built-in assistant follows one attachment, even after PID reuse.
public struct AgentBridgeEndpoint: Codable, Sendable {
    /// The application remains addressable across editor changes, but never
    /// publishes to the editor discovery file or accepts editing calls.
    public enum Scope: Sendable { case editor, application }

    public let port: UInt16
    public let token: String
    public let pid: Int32
    public let session: UUID?

    public init(port: UInt16, token: String, pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.port = port
        self.token = token
        self.pid = pid
        self.session = UUID()
    }

    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DogSC", isDirectory: true)
    }

    public var arguments: [String] {
        guard let session else { return [] }
        return ["--editor-session", String(pid), session.uuidString]
    }

    private static func file(in directory: URL, pid: Int32?) -> URL {
        directory.appendingPathComponent(pid.map { "agent-bridge-\($0).json" } ?? "agent-bridge.json")
    }

    public static func resolve(arguments: [String], in directory: URL = directory) -> Self? {
        let target: Int32?
        if arguments.isEmpty {
            target = nil
        } else {
            guard arguments.count == 3, arguments[0] == "--editor-session",
                  let pid = Int32(arguments[1]), pid > 0 else { return nil }
            target = pid
        }
        guard let data = try? Data(contentsOf: file(in: directory, pid: target)),
              let info = try? JSONDecoder().decode(Self.self, from: data),
              info.port > 0, !info.token.isEmpty, target == nil || arguments == info.arguments else { return nil }
        return info
    }

    private static func file(in directory: URL, pid: Int32, scope: Scope) -> URL {
        switch scope {
        case .editor: file(in: directory, pid: pid)
        case .application: directory.appendingPathComponent("agent-application-\(pid).json")
        }
    }

    /// Used by the bundled external client *after* identifying its own
    /// application process, including when Dev and release run together.
    public static func resolve(pid: Int32, scope: Scope, in directory: URL = directory) -> Self? {
        guard pid > 0,
              let data = try? Data(contentsOf: file(in: directory, pid: pid, scope: scope)),
              let info = try? JSONDecoder().decode(Self.self, from: data), info.pid == pid,
              info.port > 0, !info.token.isEmpty, info.session != nil else { return nil }
        return info
    }

    private func destinations(_ scope: Scope, in directory: URL) -> [URL] {
        let own = Self.file(in: directory, pid: pid, scope: scope)
        return scope == .editor ? [own, Self.file(in: directory, pid: nil)] : [own]
    }

    // Serialize publication and owner-checked removal across Dev and release.
    private func withLock(in directory: URL, _ operation: () throws -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent(".agent-bridge.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try operation()
    }

    public func publish(in directory: URL = directory, scope: Scope = .editor) throws {
        let data = try JSONEncoder().encode(self)
        try withLock(in: directory) {
            for url in destinations(scope, in: directory) {
                let tmp = directory.appendingPathComponent(".agent-bridge-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]),
                      rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    public func withdraw(in directory: URL = directory, scope: Scope = .editor) {
        try? withLock(in: directory) {
            for url in destinations(scope, in: directory) {
                guard let data = try? Data(contentsOf: url),
                      let current = try? JSONDecoder().decode(Self.self, from: data),
                      current.pid == pid, current.session == session, current.token == token else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
