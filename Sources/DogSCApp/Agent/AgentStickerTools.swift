import Foundation
import RecorderCore

extension StickerCatalog {
    /// Expose the same discoverable presets to both chat and MCP without
    /// disclosing any local library entries, favorite IDs or file locations.
    func toolResults(query: Any?) throws -> [[String: Any]] {
        guard query == nil || query is String else {
            throw AgentTimelineAccess.AccessError(message: "query must be a string.")
        }
        return builtins.filter { $0.matches(query as? String ?? "") }.map { item in
            var result: [String: Any] = [
                "stickerID": item.id, "title": item.title, "category": appLocalized(item.collection.name),
                "width": item.width
            ]
            if let design = item.inkDesign, let kind = design.inkKind, let pen = design.motion {
                result["color"] = design.ink.hexString
                result["text"] = design.text
                result["canMirror"] = design.supportsMirror
                result["canStretch"] = false
                result["style"] = pen.style.rawValue
                result["rotationDegrees"] = kind.initialRotation
                var settings: [String: Any] = ["duration": pen.duration, "delay": pen.delay]
                if kind.hasBox { settings["height"] = pen.height }
                if kind.hasEndpoints || kind == .focus || kind == .encircle { settings["stroke"] = pen.stroke }
                if kind.isArrow {
                    settings["head"] = pen.head
                    settings["bend"] = pen.bend
                }
                if kind == .focus || (kind == .marker && pen.style == .gloss) { settings["radius"] = pen.radius }
                if kind == .pointer {
                    settings["approachX"] = pen.approachX
                    settings["approachY"] = pen.approachY
                }
                result["motion"] = settings
            } else if case let .symbol(symbol) = item.source {
                result["color"] = symbol.design.ink.hexString
                result["text"] = symbol.design.text
                result["canMirror"] = symbol.canMirror
                result["canStretch"] = symbol.canStretch
            }
            return result
        }
    }
}

private struct StickerArguments: Decodable {
    let stickerID: String
    let start: Double
    let end: Double
    let width: Double?
    let opacity: Double?
    let x: Double?
    let y: Double?
    let color: HexColor?
    let text: String?
}

extension EditorStore {
    func addToolSticker(_ parameters: [String: Any], duration: Double, package: URL) throws -> StickerClip {
        guard parameters["path"] == nil, JSONSerialization.isValidJSONObject(parameters),
              let args = try? JSONDecoder().decode(StickerArguments.self, from: JSONSerialization.data(withJSONObject: parameters)),
              stickerShelf.catalog.byID[args.stickerID] != nil,
              args.start >= 0, args.end > args.start, args.end <= duration else {
            throw AgentTimelineAccess.AccessError(message: "Use a stickerID currently returned by sticker_list or supply a local image path alone. Provide start/end within the program. Use #RRGGBB for drawn sticker color.")
        }
        return try addShelfSticker(args.stickerID, at: args.start, duration: duration,
                                   position: .init(x: args.x ?? 0.5, y: args.y ?? 0.5), end: args.end,
                                   width: args.width, opacity: args.opacity ?? 1, ink: args.color,
                                   text: args.text, package: package)
    }
}
