import DogSCAgentProtocol
import Foundation
import ImageIO
import UniformTypeIdentifiers

// dogsc-mcp: a stdio MCP server that forwards tool calls to the open DogSC
// editor's local bridge (EDT-054). It holds no project state itself.

let infoURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("DogSC/agent-bridge.json")

func bridgeCall(_ method: String, _ params: [String: Any]) -> (Any?, String?) {
    guard let data = try? Data(contentsOf: infoURL),
          let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let port = info["port"] as? Int, let token = info["token"] as? String else {
        return (nil, "DogSC is not running with an editor open.")
    }
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/rpc")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 600
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONSerialization.data(withJSONObject: ["method": method, "params": params])
    let semaphore = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var value: (Any?, String?) = (nil, "No response") }
    let box = Box()
    URLSession.shared.dataTask(with: request) { data, _, error in
        defer { semaphore.signal() }
        if let error { box.value = (nil, error.localizedDescription); return }
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        box.value = (json["result"], json["error"] as? String)
    }.resume()
    semaphore.wait()
    return box.value
}

/// The editing guide (the dogsc-editor skill) travels with the server, so
/// clients without a skills folder still learn units, tools and file rules.
let instructions: String? = {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let skill = executable.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Agent/DogSC-Skill.md")
    guard var text = try? String(contentsOf: skill, encoding: .utf8) else { return nil }
    if text.hasPrefix("---"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
        text = String(text[end.upperBound...])
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}()

func send(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

/// Keep the original PNG paths and geometry in the text result. Attach bounded
/// previews so vision clients can inspect the frame in the same tool call.
func previewImages(method: String, result: Any?) -> [[String: Any]] {
    let paths: [String]
    let format: UTType
    switch method {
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

while let line = readLine(strippingNewline: true) {
    guard let data = line.data(using: .utf8),
          let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = message["method"] as? String else { continue }
    let id = message["id"]
    guard let id else { continue } // notifications need no reply
    let params = message["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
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
        send(["jsonrpc": "2.0", "id": id, "result": ["tools": AgentToolCatalog.mcpToolDictionaries()]])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        guard let methodName = AgentToolCatalog.methodByToolName[name] else {
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool \(name)"]])
            continue
        }
        let (result, error) = bridgeCall(methodName, params["arguments"] as? [String: Any] ?? [:])
        let text: String
        if let error {
            text = error
        } else if let result, JSONSerialization.isValidJSONObject(result),
                  let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            text = String(decoding: data, as: UTF8.self)
        } else {
            text = result.map { "\($0)" } ?? "ok"
        }
        send(["jsonrpc": "2.0", "id": id, "result": [
            "content": [["type": "text", "text": text]] + previewImages(method: methodName, result: result),
            "isError": error != nil,
        ]])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
    }
}
