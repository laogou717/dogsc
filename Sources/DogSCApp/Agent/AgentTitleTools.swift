import DogSCAgentProtocol
import Foundation
import RecorderCore

/// Only return the user's chosen design, never package paths, source HTML,
/// frozen screen captures or the contents of an image or sound.
@MainActor
enum AgentTitleTools {
    private typealias Issue = AgentTimelineAccess.AccessError

    private static func describe(_ entry: TitleTemplateLibrary.Entry) -> [String: Any] {
        ["id": entry.id.uuidString, "digest": entry.digest, "name": entry.name,
         "duration": entry.header.duration, "placement": entry.header.primary ? "main" : "overlay",
         "editableDesign": entry.header.singleDesign, "items": entry.header.count]
    }

    private static func decode<T: Decodable>(_ type: T.Type, from object: [String: Any]) throws -> T {
        guard JSONSerialization.isValidJSONObject(object),
              let result = try? JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object)) else {
            throw Issue(message: "Invalid title arguments. Check the field types, color values and supported options.")
        }
        return result
    }

    private static func validate(_ args: [String: Any], for method: String) throws {
        guard let spec = AgentToolCatalog.all.first(where: { $0.method == method }),
              Set(args.keys).isSubset(of: spec.properties.keys),
              args.values.allSatisfy({ !($0 is NSNull) }) else {
            throw Issue(message: "Unknown or null title parameter. Omit unused options.")
        }
    }

    private struct Query: Decodable {
        var mine: Bool?
        var query: String?
        var offset: Int?
    }

    static func list(_ params: [String: Any], library: TitleTemplateLibrary) throws -> [String: Any] {
        try validate(params, for: "title.list")
        let args = try decode(Query.self, from: params)
        let q = args.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let start = max(0, args.offset ?? 0)
        var entries = [[String: Any]]()
        if args.mine == true {
            entries = library.entries.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }.map { describe($0) }
        } else {
            for folder in TitleScene.Folder.allCases {
                for scene in folder.scenes {
                    let spec = scene.definition
                    guard q.isEmpty || [scene.rawValue, folder.rawValue, appLocalized(folder.rawValue), spec.name,
                                        appLocalized(spec.name)].contains(where: { $0.localizedCaseInsensitiveContains(q) }) else { continue }
                    entries.append(["id": scene.rawValue, "name": appLocalized(spec.name),
                        "category": appLocalized(folder.rawValue), "duration": spec.duration, "sound": appLocalized(spec.sound),
                        "placement": scene.isOverlay ? "overlay" : "main"])
                }
            }
        }
        return ["titles": Array(entries.dropFirst(min(start, entries.count)).prefix(50)), "total": entries.count]
    }

    private static func entry(id: String, digest: String?, library: TitleTemplateLibrary) throws -> TitleTemplateLibrary.Entry {
        guard let uuid = UUID(uuidString: id), let digest, let item = try? library.entry(uuid), item.digest == digest else {
            throw Issue(message: "Missing or outdated template. Use the exact id and digest from title_list(mine:true) or title_create.")
        }
        return item
    }

    private static func supportedStyle(_ scene: TitleScene?) -> Set<String> {
        var keys: Set<String> = ["layerAspect", "layerX", "layerY"]
        guard let scene else { return keys.union(["background"]) }
        keys.formUnion(["font", "textColor"])
        if scene.canTintBackground { keys.insert("background") }
        if scene.avatarSlot || scene.hasPhotograph || scene.portraitSlot {
            keys.formUnion(["picture", "fitPicture", "pictureX", "pictureY", "pictureZoom"])
        }
        if scene == .tapThree || scene == .holdThree { keys.formUnion(["accent", "badges"]) }
        if scene.avatarSlot { keys.insert("accent") }
        if scene == .profile { keys.insert("fromRight") }
        if scene == .clowned { keys.formUnion(["noseX", "noseY", "noseScale"]) }
        if scene.intensityLabel != nil { keys.insert("strength") }
        return keys
    }

    static func read(_ params: [String: Any], library: TitleTemplateLibrary) async throws -> [String: Any] {
        try validate(params, for: "title.read")
        guard let id = params["id"] as? String else { throw TitleIssue.invalidTemplate }
        let draft: TitleTemplate
        var answer: [String: Any]
        if let scene = TitleScene(rawValue: id) {
            draft = .builtIn(scene)
            answer = ["id": id, "name": draft.name, "duration": draft.duration,
                      "placement": scene.isOverlay ? "overlay" : "main", "editableDesign": true]
        } else {
            let source = try entry(id: id, digest: params["digest"] as? String, library: library)
            answer = describe(source)
            guard source.header.singleDesign else { return answer }
            draft = try await library.load(source)
        }
        guard let motion = draft.motions.first, let design = motion.design else { throw TitleIssue.invalidTemplate }
        let allowed = supportedStyle(design.scene)
        answer["scene"] = design.scene?.rawValue ?? TitleDesign.customID
        let fields = design.scene?.definition.fields ?? []
        answer["fields"] = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.text(in: motion.clip.properties)) })
        answer["limits"] = fields.map { ["name": $0.name, "limit": $0.limit, "digitsOnly": $0.digitsOnly] as [String: Any] }
        answer["styleKeys"] = allowed.sorted()
        answer["style"] = try AgentTimelineAccess.object(design.style).filter { allowed.contains($0.key) }
        answer["layers"] = try design.layers.map { layer in
            var result = try AgentTimelineAccess.object(layer)
            result.removeValue(forKey: "id")
            return result
        }
        if let sound = motion.clip.soundtrack {
            answer["sound"] = TitleScene(soundKey: sound.path)?.rawValue ?? "custom"
            answer["volume"] = sound.volume
            answer["muted"] = sound.isMuted == true
        } else {
            answer["sound"] = "none"
        }
        return answer
    }

    private enum Placement: String, Decodable { case main, overlay }
    private struct Creation: Decodable {
        var name: String
        var baseID, digest: String?
        var placement: Placement?
        var duration: Double?
        var fields: [String: String]?
        var sound, soundPath: String?
        var volume: Double?
        var muted: Bool?
    }

    static func create(_ params: [String: Any], library: TitleTemplateLibrary) async throws -> [String: Any] {
        try validate(params, for: "title.create")
        let args = try decode(Creation.self, from: params)
        var draft: TitleTemplate
        var baseEntry: TitleTemplateLibrary.Entry?
        if let base = args.baseID {
            if let preset = TitleScene(rawValue: base) {
                draft = .builtIn(preset)
            } else {
                let source = try entry(id: base, digest: args.digest, library: library)
                guard source.header.singleDesign else {
                    throw Issue(message: "Use a single editable design as baseID. A group can be placed and edited on the timeline.")
                }
                baseEntry = source
                draft = try await library.load(source)
            }
        } else {
            guard params["layers"] != nil, args.digest == nil else {
                throw Issue(message: "Supply layers for a blank title, or a baseID.")
            }
            draft = .blank()
        }
        draft.name = args.name
        draft = try draft.placedOnMain(args.placement.map { $0 == .main })
        var motion = draft.motions[0]
        guard var design = motion.design else { throw TitleIssue.invalidTemplate }
        if let duration = args.duration {
            let floor = design.scene?.definition.duration ?? 0.25
            let minimum = min(motion.clip.timing.duration, max(0.15, (floor - motion.clip.timeOffset) / motion.clip.playbackRate))
            guard (minimum...600).contains(duration) else {
                throw Issue(message: "Use duration between \(minimum) and 600 seconds for this design.")
            }
            motion.resize(to: duration)
        }
        for (key, value) in args.fields ?? [:] {
            guard let field = design.scene?.definition.fields.first(where: { $0.name == key }),
                  field.normalized(value) == value else {
                throw Issue(message: "Unknown or out-of-range field \(key). See title_read for text limits.")
            }
            motion.clip.properties[key] = value == field.sample ? nil : .string(value)
        }

        var images = [String: String]()
        func image(_ value: String) async throws -> String {
            if draft.files[value] != nil, value.hasSuffix(".png") { return value }
            if let cached = images[value] { return cached }
            guard value.hasPrefix("/") else { throw Issue(message: "Supply an absolute local image path or a base asset key.") }
            let url = URL(fileURLWithPath: value)
            let bytes = try await Task.detached { try TitleTemplate.picture(url) }.value
            let key = try draft.add(bytes, type: "png")
            images[value] = key
            return key
        }
        if let input = params["style"] {
            let keys = supportedStyle(design.scene)
            guard let values = input as? [String: Any], Set(values.keys).isSubset(of: keys) else {
                throw Issue(message: "Supported style keys: " + keys.sorted().joined(separator: ", "))
            }
            var style = try AgentTimelineAccess.object(design.style)
            style.merge(values, uniquingKeysWith: { _, new in new })
            design.style = try decode(TitleDesign.Style.self, from: style)
            if let asset = design.style.picture { design.style.picture = try await image(asset) }
            guard Set(design.style.badges.keys).isSubset(of: ["0", "1", "2"]) else {
                throw Issue(message: "badges uses keys 0 (like), 1 (coin), 2 (save).")
            }
            for (key, value) in design.style.badges {
                design.style.badges[key] = try await image(value)
            }
        }
        if let input = params["layers"] {
            guard let layers = input as? [[String: Any]], layers.count <= 32 else { throw TitleIssue.invalidTemplate }
            design.layers = []
            for fields in layers {
                try Task.checkCancellation()
                guard let kind = (fields["kind"] as? String).flatMap(TitleDesign.Kind.init(rawValue:)) else {
                    throw Issue(message: "A layer needs a supported kind such as text, image or box.")
                }
                var values = try AgentTimelineAccess.object(TitleDesign.Layer.make(kind))
                guard fields["id"] == nil, Set(fields.keys).isSubset(of: Set(values.keys).union(["asset"])),
                      kind == .text || (fields["text"] as? String ?? "").isEmpty,
                      kind != .text || fields["text"] is String,
                      (kind == .image) == (fields["asset"] != nil) else {
                    throw Issue(message: "Text layers need text. Image layers need asset. Do not supply IDs.")
                }
                values.merge(fields, uniquingKeysWith: { _, new in new })
                var layer = try decode(TitleDesign.Layer.self, from: values)
                if let url = layer.asset { layer.asset = try await image(url) }
                design.layers.append(layer)
            }
        }
        motion.design = design
        if let path = args.soundPath {
            guard args.sound == nil, path.hasPrefix("/") else {
                throw Issue(message: "Supply either sound or a local absolute soundPath.")
            }
            let url = URL(fileURLWithPath: path)
            let bytes = try await Task.detached { try TitleTemplate.sound(url) }.value
            motion.clip.soundtrack = .init(path: try draft.add(bytes, type: url.pathExtension.lowercased()))
        } else if let key = args.sound {
            if key == "none" { motion.clip.soundtrack = nil }
            else if let scene = TitleScene(rawValue: key) { motion.clip.soundtrack = .init(path: scene.soundKey) }
            else { throw Issue(message: "Omit sound to keep it, choose a built-in ID, or specify none.") }
        }
        if args.muted != nil || args.volume != nil {
            guard motion.clip.soundtrack != nil else { throw TitleIssue.audio }
            if let volume = args.volume { motion.clip.soundtrack?.volume = volume }
            if let muted = args.muted { motion.clip.soundtrack?.isMuted = muted }
        }
        draft.motions[0] = motion
        if let baseEntry, try library.entry(baseEntry.id) != baseEntry { throw TitleIssue.changed }
        let saved = try await library.save(draft)
        var result = describe(saved)
        result["placed"] = false
        return result
    }

    private struct Insertion: Decodable {
        var id, digest: String
        var start: Double
        var placement: Placement?
    }
    static func place(_ params: [String: Any], store: EditorStore, duration: Double,
                      durations: [UUID: Double], session: EditorMediaSession?) async throws -> TitleTemplatePlacement {
        try validate(params, for: "title.place")
        let args = try decode(Insertion.self, from: params)
        let item = try entry(id: args.id, digest: args.digest, library: store.titleLibrary)
        let main = args.placement.map { $0 == .main } ?? item.header.primary
        guard !item.header.scripts, args.start >= 0, args.start <= duration,
              main || args.start + item.header.duration <= duration + 0.000_001 else {
            throw Issue(message: "Use an editable title or native group. Choose a valid insertion time. Overlays must end inside the program.")
        }
        return try await store.placeSavedTitle(item.id, digest: item.digest, at: args.start, onMain: main,
                                              sourceDurations: durations, session: session)
    }
}

extension TitleTemplatePlacement {
    var clipIDs: [UUID] {
        items.compactMap { value -> UUID? in
            switch value {
            case .primarySegment(let id), .animation(let id), .sticker(let id), .audioClip(let id): id
            default: nil
            }
        }.sorted { $0.uuidString < $1.uuidString }
    }
}
