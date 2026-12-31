import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    func stopBridge() {
        cancelRunning()
        channel.stop()
    }

    func start() {
        guard self === Self.shared, (isHeadlessMode || Channel.isDogSC) else { return }
        channel.customEndpointURL = headlessEndpointOutURL
        channel.onReady = onBridgeReady
        channel.start { [weak self] method, params in
            guard let self else { throw CancellationError() }
            #if !DOGSC_HEADLESS_ONLY
            if !self.isHeadlessMode {
                guard !AgentProjectCommands.shared.switching, !AgentProjectCommands.shared.terminating,
                      let model = WindowCoordinator.activeEditorModel, model.phase == .editor,
                      !model.projectTransitionInProgress, !model.project.awaitingFirstImport,
                      let active = model.currentSession?.packageURL,
                      AgentProjectCommands.sameProject(self.projectPackageURL(), active) else {
                    throw BridgeError(message: "DogSC is switching projects. Wait for the intended editor before continuing.")
                }
            }
            #endif
            return try await call(method, params)
        }
    }

    @MainActor final class Channel {
        static var isDogSC: Bool { AppIdentity.isApplication }

        typealias Handler = @MainActor (String, [String: Any]) async throws -> Any
        private let scope: AgentBridgeEndpoint.Scope
        private let directory: URL
        private let queue = DispatchQueue(label: "cn.laogou.dogsc.agent-bridge", qos: .userInitiated)
        private var listener: NWListener?
        private(set) var endpoint: AgentBridgeEndpoint?
        fileprivate var handler: Handler?
        var customEndpointURL: URL?
        var onReady: (@MainActor (AgentBridgeEndpoint) -> Void)?

        init(scope: AgentBridgeEndpoint.Scope, directory: URL = AgentBridgeEndpoint.directory) {
            self.scope = scope
            self.directory = directory
        }

        func stop() {
            listener?.cancel()
            listener = nil
            handler = nil
            endpoint?.withdraw(in: directory, scope: scope)
            endpoint = nil
        }

        func start(_ handler: @escaping Handler) {
            guard listener == nil else { return }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            guard let listener = try? NWListener(using: parameters) else { return }
            let state = OSAllocatedUnfairLock(initialState: BridgeTransportState())
            let queue = self.queue
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                AgentBridgeServer.serve(connection, on: queue, state: state, channel: self, expectedToken: token)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port?.rawValue else { self.stop(); return }
                        let info = AgentBridgeEndpoint(port: port, token: token)
                        self.endpoint = info
                        do {
                            try info.publish(in: self.directory, scope: self.scope)
                            if let customURL = self.customEndpointURL {
                                let data = try JSONEncoder().encode(info)
                                try FileManager.default.createDirectory(
                                    at: customURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true
                                )
                                FileManager.default.createFile(
                                    atPath: customURL.path,
                                    contents: data,
                                    attributes: [.posixPermissions: 0o600]
                                )
                            }
                            self.onReady?(info)
                        } catch { self.stop() }
                    case .failed, .cancelled: self.stop()
                    default: break
                    }
                }
            }
            self.handler = handler
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    nonisolated private static let maxHTTPBodyBytes = 8 << 20
    nonisolated private static let maxConcurrentConnections = 16

    final class ConnectionLifecycle: @unchecked Sendable {
        var cleanedUp = false
        var activeRPC: Task<Void, Never>?
        var readTimeout: DispatchWorkItem?
    }

    nonisolated private static func serve(
        _ connection: NWConnection,
        on queue: DispatchQueue,
        state: OSAllocatedUnfairLock<BridgeTransportState>, channel: Channel, expectedToken: String
    ) {
        let accepted = state.withLock { s -> Bool in
            guard s.activeConnections < maxConcurrentConnections else { return false }
            s.activeConnections += 1
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        let lifecycle = ConnectionLifecycle()
        let cleanup: @Sendable () -> Void = {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !lifecycle.cleanedUp else { return }
            lifecycle.cleanedUp = true
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            lifecycle.activeRPC?.cancel()
            lifecycle.activeRPC = nil
            state.withLock { $0.activeConnections = max(0, $0.activeConnections - 1) }
        }
        connection.stateUpdateHandler = { connState in
            switch connState {
            case .failed, .cancelled:
                cleanup()
            default:
                break
            }
        }
        let timeout = DispatchWorkItem {
            guard lifecycle.activeRPC == nil else { return }
            connection.cancel()
        }
        lifecycle.readTimeout = timeout
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        connection.start(queue: queue)
        receive(connection, on: queue, buffer: Data(), onRequest: { request in
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            lifecycle.activeRPC = Task.detached(priority: .userInitiated) {
                let response = await handleOnBackground(request, channel: channel, expectedToken: expectedToken)
                guard !Task.isCancelled else {
                    queue.async { connection.cancel() }
                    return
                }
                queue.async {
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }, onBadRequest: { message in
            lifecycle.readTimeout?.cancel()
            lifecycle.readTimeout = nil
            let response = http(400, ["error": message])
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        })
    }

    nonisolated private static func receive(
        _ connection: NWConnection,
        on queue: DispatchQueue,
        buffer: Data,
        onRequest: @escaping @Sendable (Request) -> Void,
        onBadRequest: @escaping @Sendable (String) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            switch parse(buffer) {
            case .complete(let request):
                onRequest(request)
            case .invalid(let message):
                onBadRequest(message)
            case .incomplete:
                if isComplete || error != nil || buffer.count > maxHTTPBodyBytes + 65_536 {
                    connection.cancel()
                } else {
                    receive(connection, on: queue, buffer: buffer, onRequest: onRequest, onBadRequest: onBadRequest)
                }
            }
        }
    }

    struct Request: Equatable, Sendable { let method: String; let path: String; let headers: [String: String]; let body: Data }

    enum ParseResult: Equatable, Sendable {
        case incomplete
        case invalid(String)
        case complete(Request)
    }

    nonisolated static func parse(_ data: Data) -> ParseResult {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 65_536 ? .invalid("HTTP header too large.") : .incomplete
        }
        guard let head = String(data: data[..<range.lowerBound], encoding: .utf8) else {
            return .invalid("Invalid HTTP header encoding.")
        }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return .invalid("Malformed HTTP request line.") }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let transfer = headers["transfer-encoding"], !transfer.isEmpty {
            return .invalid("Chunked transfer encoding is not supported.")
        }
        let length: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0, parsed <= maxHTTPBodyBytes else {
                return .invalid("Invalid or oversized Content-Length.")
            }
            length = parsed
        } else {
            length = 0
        }
        let body = data[range.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .complete(Request(method: String(parts[0]), path: String(parts[1]), headers: headers, body: Data(body.prefix(length))))
    }

    nonisolated private static func handleOnBackground(_ request: Request, channel: Channel, expectedToken: String) async -> Data {
        guard !expectedToken.isEmpty, request.headers["authorization"] == "Bearer \(expectedToken)" else {
            return http(401, ["error": "unauthorized"])
        }
        guard request.method == "POST", request.path == "/rpc",
              let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let method = json["method"] as? String else {
            return http(400, ["error": "POST /rpc with {\"method\":…, \"params\":{…}}"])
        }
        let paramsBox = SendableParamsBox(value: json["params"] as? [String: Any] ?? [:])
        do {
            let result = try await invokeOnMainActor(method: method, params: paramsBox, channel: channel, expectedToken: expectedToken)
            return http(200, ["result": result.value])
        } catch {
            return http(200, ["error": error.localizedDescription])
        }
    }

    @MainActor
    static func invokeOnMainActor(method: String, params: SendableParamsBox, channel: Channel, expectedToken: String) async throws -> SendableJSONBox {
        guard channel.endpoint?.token == expectedToken, let handler = channel.handler else {
            throw BridgeError(message: "DogSC session changed. Stop this request.")
        }
        try Task.checkCancellation()
        let value = try await handler(method, params.value)
        return SendableJSONBox(value: value)
    }

    nonisolated private static func http(_ status: Int, _ object: Any) -> Data {
        let finalStatus: Int
        let body: Data
        if JSONSerialization.isValidJSONObject(object),
           let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            finalStatus = status
            body = encoded
        } else {
            finalStatus = 500
            body = Data("{\"error\":\"Failed to serialize bridge response.\"}".utf8)
        }
        var head = "HTTP/1.1 \(finalStatus) \(finalStatus == 200 ? "OK" : "Error")\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

}
