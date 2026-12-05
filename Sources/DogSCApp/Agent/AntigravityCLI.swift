import Foundation

/// Antigravity's headless protocol differs from the former Gemini CLI.
/// Keep catalog and stream parsing independent of the chat view lifecycle.
enum AntigravityCLI {
    struct Model: Sendable {
        let slug: String
        let name: String
    }

    struct GroupedModel: Equatable, Sendable {
        let slug: String
        let name: String
        let efforts: [String]
        let defaultEffort: String
        let variantSlugs: [String: String]
    }

    private static let effortOrder = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// Collapses flat `(Low)/(Medium)/(High)/(XHigh)` Antigravity model rows
    /// into one model entry with selectable effort variants, while preserving
    /// non-effort models (such as `Orchestrator (Neon)`) untouched.
    static func groupedModels(from models: [Model]) -> [GroupedModel] {
        struct Bucket {
            let baseName: String
            var variants: [(effort: String, slug: String)] = []
            var rawModel: Model?
        }
        var order: [String] = []
        var buckets: [String: Bucket] = [:]

        func parseEffortSuffix(_ name: String) -> (base: String, effort: String)? {
            guard name.hasSuffix(")"),
                  let open = name.lastIndex(of: "("),
                  open > name.startIndex else { return nil }
            let inside = name[name.index(after: open)..<name.index(before: name.endIndex)]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard effortOrder.contains(inside) else { return nil }
            let base = name[..<open].trimmingCharacters(in: .whitespaces)
            guard !base.isEmpty else { return nil }
            return (base, inside)
        }

        for model in models {
            if let parsed = parseEffortSuffix(model.name) {
                let key = "family:\(parsed.base.lowercased())"
                if buckets[key] == nil {
                    order.append(key)
                    buckets[key] = Bucket(baseName: parsed.base)
                }
                if !buckets[key]!.variants.contains(where: { $0.effort == parsed.effort }) {
                    buckets[key]!.variants.append((parsed.effort, model.slug))
                }
            } else {
                let key = "single:\(model.slug)"
                if buckets[key] == nil {
                    order.append(key)
                    buckets[key] = Bucket(baseName: model.name, variants: [], rawModel: model)
                }
            }
        }

        return order.compactMap { key -> GroupedModel? in
            guard let bucket = buckets[key] else { return nil }
            if let raw = bucket.rawModel {
                return GroupedModel(slug: raw.slug, name: raw.name, efforts: [], defaultEffort: "", variantSlugs: [:])
            }
            let sorted = bucket.variants.sorted { a, b in
                (effortOrder.firstIndex(of: a.effort) ?? 99) < (effortOrder.firstIndex(of: b.effort) ?? 99)
            }
            let efforts = sorted.map(\.effort)
            let defaultEffort = efforts.contains("medium") ? "medium"
                : (efforts.contains("high") ? "high" : (efforts.first ?? ""))
            let map = Dictionary(uniqueKeysWithValues: sorted.map { ($0.effort, $0.slug) })
            if sorted.count == 1, let only = sorted.first {
                return GroupedModel(
                    slug: only.slug,
                    name: "\(bucket.baseName) (\(only.effort.capitalized))",
                    efforts: [],
                    defaultEffort: "",
                    variantSlugs: [:]
                )
            }
            return GroupedModel(
                slug: "family:\(bucket.baseName)",
                name: bucket.baseName,
                efforts: efforts,
                defaultEffort: defaultEffort,
                variantSlugs: map
            )
        }
    }

    static func models(from output: String) -> [Model] {
        var seen = Set<String>()
        let headerSlugs: Set<String> = ["slug", "id", "model", "name", "alias"]
        return output.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("-"), !line.hasPrefix("=") else { return nil }
            let separator = line.range(of: "\t")
                ?? line.range(of: #"\s{2,}"#, options: .regularExpression)
            guard let separator else { return nil }
            let slug = String(line[..<separator.lowerBound])
            let name = line[separator.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !headerSlugs.contains(slug.lowercased()),
                  slug.range(of: #"^[A-Za-z0-9][A-Za-z0-9._/-]*$"#, options: .regularExpression) != nil,
                  !name.isEmpty, seen.insert(slug).inserted else { return nil }
            return Model(slug: slug, name: name)
        }
    }

    struct StreamUpdate: Sendable {
        struct Text: Sendable {
            let key: String
            let value: String
        }
        var texts: [Text] = []
        var event = ""
        var conversationID: String?
        var state: String?
        var stepIndex: Int?
        var toolName: String?
        var toolDetail: String?
        var finishedTool = false
        var status: String?
        var error: String?
        var usage: [String: Int]?
        var configuration: [String: String]?
    }

    struct StreamDecoder {
        private var steps: [Int: String] = [:]

        mutating func consume(_ event: [String: Any]) -> StreamUpdate {
            var update = StreamUpdate()
            update.event = event["event"] as? String ?? ""
            update.conversationID = event["conversation_id"] as? String
            switch event["event"] as? String {
            case "init":
                update.configuration = (event["init"] as? [String: Any])?.compactMapValues { $0 as? String }
            case "step_update":
                guard let step = event["step_update"] as? [String: Any] else { return update }
                let state = step["state"] as? String
                update.state = state
                update.stepIndex = step["step_index"] as? Int
                update.conversationID = step["conversation_id"] as? String ?? update.conversationID
                if step["step_type"] as? String == "tool" {
                    update.toolName = step["tool_name"] as? String
                    let info = step["tool_info"] as? [String: Any]
                    if update.toolName == "call_mcp_tool", let call = info?["parameters"] as? [String: Any],
                       call["ServerName"] as? String == "dogsc", let tool = call["ToolName"] as? String {
                        update.toolName = tool
                    }
                    if let parameters = info?["parameters"], JSONSerialization.isValidJSONObject(parameters),
                       let data = try? JSONSerialization.data(withJSONObject: parameters, options: [.sortedKeys]) {
                        update.toolDetail = String(String(decoding: data, as: UTF8.self).prefix(2_000))
                    }
                    if state == "DONE" { update.finishedTool = true }
                } else if step["step_type"] as? String == "agent_response", let index = update.stepIndex {
                    if let delta = step["text_delta"] as? String, !delta.isEmpty {
                        steps[index, default: ""] += delta
                        update.texts.append(.init(key: String(index), value: steps[index] ?? ""))
                    }
                }
            case "result":
                guard let result = event["result"] as? [String: Any] else { return update }
                update.conversationID = result["conversation_id"] as? String ?? update.conversationID
                update.status = (result["status"] as? String)?.uppercased() ?? "ERROR"
                update.usage = result["usage"] as? [String: Int]
                if let response = result["response"] as? String {
                    let text = response.trimmingCharacters(in: .whitespacesAndNewlines)
                    let emitted = steps.keys.sorted().compactMap { steps[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if !text.isEmpty, emitted.last != text, emitted.joined(separator: "\n\n") != text {
                        update.texts.append(.init(key: "result", value: text))
                    }
                }
                if update.status != "SUCCESS" {
                    update.error = result["error"] as? String
                        ?? (result["error"] as? [String: Any])?["message"] as? String
                        ?? "Antigravity CLI: \(update.status ?? "ERROR")"
                }
                steps = [:]
            case "error":
                update.status = "ERROR"
                update.error = event["message"] as? String
                    ?? event["error"] as? String
                    ?? (event["error"] as? [String: Any])?["message"] as? String
                    ?? "Antigravity CLI returned an error."
            default: break
            }
            return update
        }
    }
}
