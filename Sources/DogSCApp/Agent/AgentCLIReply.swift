import Foundation

/// Model messages arrive before process exit. A final response may be a
/// repeat of the last block, a concatenation of blocks, or the only reply.
/// Partial thought/text deltas never qualify as a completed request.
struct AgentCLIReply: Sendable {
    private var blocks: [String] = []
    private var terminalSuccess: Bool?
    private var result: String?
    private(set) var error: String?

    struct Completion: Equatable {
        let succeeded: Bool
        let additionalText: String?
    }

    private mutating func record(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        blocks.append(text)
        return text
    }

    mutating func consumeCodex(_ event: [String: Any]) -> String? {
        switch event["type"] as? String {
        case "item.completed":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message" else { return nil }
            return record(item["text"] as? String)
        case "turn.completed":
            terminalSuccess = true
        case "turn.failed":
            terminalSuccess = false
            error = (event["error"] as? [String: Any])?["message"] as? String ?? event["error"] as? String
        default: break
        }
        return nil
    }

    mutating func consumeClaude(_ event: [String: Any]) -> [String] {
        switch event["type"] as? String {
        case "assistant":
            let parts = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return parts.compactMap { part in
                guard part["type"] as? String == "text" else { return nil }
                return record(part["text"] as? String)
            }
        case "result":
            result = event["result"] as? String
            let failed = event["is_error"] as? Bool == true || (event["subtype"] as? String)?.hasPrefix("error") == true
            terminalSuccess = !failed
            if failed {
                error = ([result].compactMap { $0 } + (event["errors"] as? [String] ?? [])).joined(separator: "\n")
            }
        default: break
        }
        return []
    }

    func completion(status: Int32, lastMessageFile: String? = nil) -> Completion {
        // Codex can deliver a final message via its output file even if the
        // terminal JSON event was lost. An explicit failure always wins.
        let fileText = lastMessageFile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let success = status == 0 && (terminalSuccess ?? (fileText?.isEmpty == false))
        return Completion(succeeded: success,
                          additionalText: success ? Self.additionalText(fileText ?? result, after: blocks) : nil)
    }

    static func additionalText(_ raw: String?, after blocks: [String]) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != blocks.last else { return nil }
        if blocks.count > 1 {
            let combined = blocks.joined(separator: "\n\n")
            if combined == text || combined.hasSuffix("\n\n" + text) { return nil }
        }
        return text
    }
}
