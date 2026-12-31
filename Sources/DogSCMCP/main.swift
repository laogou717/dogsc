import DogSCAgentProtocol
import Foundation
import ImageIO
import UniformTypeIdentifiers
import os

// dogsc-mcp: a stdio MCP server for the application and editor bridges. It holds no project state itself.

let editorArguments = Array(CommandLine.arguments.dropFirst())

let outputQueue = DispatchQueue(label: "cn.laogou.dogsc-mcp.stdout")
let rpcGroup = DispatchGroup()
let inFlight = OSAllocatedUnfairLock(initialState: [String: Task<Void, Never>]())

let bridgeSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 600
    config.timeoutIntervalForResource = 900
    return URLSession(configuration: config)
}()

func requestKey(_ id: Any) -> String {
    if let s = id as? String { return "s:\(s)" }
    if let n = id as? NSNumber { return "n:\(n)" }
    return String(describing: id)
}

func send(_ object: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    outputQueue.async {
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

func startBridgeCall(requestID: Any, method: String, params: [String: Any]) {
    let key = requestKey(requestID)
    inFlight.withLock { tasks in
        guard tasks[key] == nil else { return }
        rpcGroup.enter()
        tasks[key] = Task {
            defer {
                _ = inFlight.withLock { $0.removeValue(forKey: key) }
                rpcGroup.leave()
            }
            do {
                let route = try await AgentBridgeRoute.resolve(method: method, arguments: editorArguments,
                    runningPID: { try InstalledApplication().runningPID() },
                    launch: { try await InstalledApplication().launch() })
                try Task.checkCancellation()
                switch route {
                case .stopped:
                    sendToolResult(id: requestID, method: method, result: ["running": false, "state": "stopped"] as [String: Any], error: nil)
                case .needsRestart:
                    sendToolResult(id: requestID, method: method, result: ["running": true, "state": "restartRequired",
                        "editorReady": false] as [String: Any], error: nil)
                case .connected(let info):
                    try await forward(id: requestID, method: method, params: params, endpoint: info)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as NSError).code == NSURLErrorCannotConnectToHost
                    ? "DogSC 的连接已变更。请先核对当前项目，勿自动重复操作。" : error.localizedDescription
                sendToolResult(id: requestID, method: method, result: nil, error: message)
            }
        }
    }
}

func forward(id: Any, method: String, params: [String: Any], endpoint: AgentBridgeEndpoint) async throws {
    guard let url = URL(string: "http://127.0.0.1:\(endpoint.port)/rpc") else { throw URLError(.badURL) }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 900
    request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // This is transport metadata, separate from model-supplied tool arguments.
    request.httpBody = try JSONSerialization.data(withJSONObject: [
        "method": method, "params": params, "editorBound": !editorArguments.isEmpty
    ] as [String: Any])
    let (data, _) = try await bridgeSession.data(for: request)
    try Task.checkCancellation()
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw URLError(.cannotParseResponse)
    }
    sendToolResult(id: id, method: method, result: json["result"], error: json["error"] as? String)
}

func sendToolResult(id: Any, method: String, result: Any?, error: String?) {
    let text: String
    if let error {
        text = error
    } else if let result, JSONSerialization.isValidJSONObject(result),
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]) {
        text = String(decoding: data, as: UTF8.self)
    } else {
        text = result.map { "\($0)" } ?? "ok"
    }
    send(["jsonrpc": "2.0", "id": id, "result": [
        "content": [["type": "text", "text": text]] + previewImages(method: method, result: result),
        "isError": error != nil,
    ]])
}

/// The editing guide (the dogsc-editor skill) travels with the server, so
/// clients without a skills folder still learn units, tools and file rules.
let instructions: String? = {
    // The in-app CLIs already received this exact guide in their briefing.
    // External integrations still need the complete standalone instructions.
    guard editorArguments.first != "--editor-session" else { return nil }
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let skill = executable.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Agent/DogSC-Skill.md")
    guard var text = try? String(contentsOf: skill, encoding: .utf8) else { return nil }
    if text.hasPrefix("---"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
        text = String(text[end.upperBound...])
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}()

/// Keep the original PNG paths and geometry in the text result. Attach bounded
/// previews so vision clients can inspect the frame in the same tool call.
func previewImages(method: String, result: Any?) -> [[String: Any]] {
    let paths: [String]
    let format: UTType
    switch method {
    case "canvas.review":
        // Already a bounded (at most 1008 px) JPEG. Avoid a second lossy pass.
        guard let path = (result as? [String: Any])?["path"] as? String,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return [] }
        return [["type": "image", "mimeType": "image/jpeg", "data": data.base64EncodedString()]]
    case "canvas.snapshot":
        guard let path = (result as? [String: Any])?["path"] as? String else { return [] }
        paths = [path]
        format = .jpeg
    case "html.preview":
        paths = result as? [String] ?? []
        format = .png // A motion page may be transparent.
    default: return []
    }
    return paths.compactMap { path in
        let url = URL(fileURLWithPath: path)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 1024]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, frame, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ["type": "image", "mimeType": format == .png ? "image/png" : "image/jpeg",
                "data": data.base64EncodedString()]
    }
}

// One stdio process serves one client. The in-app Codex session identifies
// itself explicitly, external Codex clients send their name at initialize.
func runServer() {
    var usesCodexSound = ProcessInfo.processInfo.environment["DOGSC_CODEX_SOUND"] == "1"
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else { continue }
        let params = message["params"] as? [String: Any] ?? [:]
        if method == "notifications/cancelled" {
            if let cancelledID = params["requestId"] {
                let key = requestKey(cancelledID)
                let task = inFlight.withLock { $0[key] }
                task?.cancel()
            }
            continue
        }
        guard let id = message["id"] else { continue } // other notifications need no reply
        switch method {
        case "initialize":
            if let client = params["clientInfo"] as? [String: Any],
               let name = client["name"] as? String, name.lowercased().hasPrefix("codex") {
                usesCodexSound = true
            }
            var result: [String: Any] = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "dogsc", "version": "1.0"],
            ]
            if let instructions { result["instructions"] = instructions }
            send(["jsonrpc": "2.0", "id": id, "result": result])
        case "ping":
            send(["jsonrpc": "2.0", "id": id, "result": [:]])
        case "tools/list":
            send(["jsonrpc": "2.0", "id": id, "result": ["tools": AgentToolCatalog.mcpToolDictionaries(forCodex: usesCodexSound, external: editorArguments.isEmpty)]])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let methodName = AgentToolCatalog.methodByToolName[name]
                ?? (editorArguments.isEmpty ? AgentToolCatalog.applicationMethods[name] : nil) else {
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool \(name)"]])
                continue
            }
            var arguments = params["arguments"] as? [String: Any] ?? [:]
            if usesCodexSound && (name == "sound_create" || (name == "html_create" && arguments["sound"] != nil)) {
                sendToolResult(id: id, method: methodName, result: nil, error:
                    "Use OpenAI Sound (audiogen:generate-audio) for new audio. Pass its local WAV to html_create.soundPath or timeline_add_audio.path. If unavailable, report the missing sound and continue independent edits.")
                continue
            }
            if usesCodexSound && (name == "html_create" || name == "html_update") {
                // The editor can distinguish new synthesized cues from preserved
                // template sounds, embedded recordings and edits to existing cues.
                arguments["allowNewLocalSounds"] = false
            }
            startBridgeCall(requestID: id, method: methodName, params: arguments)
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
        }
    }

    // Drain in-flight work and stdout before exiting on stdin EOF.
    rpcGroup.wait()
    outputQueue.sync {}
}

// Reading stdin and draining requests must not block Launch Services or
// NSRunningApplication's main run loop during a cold launch.
DispatchQueue.global(qos: .userInitiated).async {
    runServer()
    exit(EXIT_SUCCESS)
}
RunLoop.main.add(Port(), forMode: .default)
RunLoop.main.run()
