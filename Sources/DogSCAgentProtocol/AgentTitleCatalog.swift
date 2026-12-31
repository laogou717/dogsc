import Foundation

/// Both clients create the same native documents. The shelf, timeline, and
/// user-authored HTML template packs have deliberately separate operations.
extension AgentToolCatalog {
    static let titleList = AgentToolSpec(
        name: "title_list", method: "title.list",
        description: "Find built-in editable titles and effects by name or category. Set mine:true only when the user wants to browse their saved titles. Returns IDs, not local paths.",
        properties: ["query": .string, "mine": .boolean, "offset": .integer])

    static let titleRead = AgentToolSpec(
        name: "title_read", method: "title.read",
        description: "Read a built-in ID or a saved title ID + digest before making a variation. Returns supported style keys, editable text, layers and opaque asset keys. No media contents. Groups are placed together then edited as separate clips.",
        properties: ["id": .string, "digest": .string], required: ["id"])

    static let titleCreate = AgentToolSpec(
        name: "title_create", method: "title.create",
        description: "Save a NEW editable title in My Templates. Never places it or overwrites another title. For a blank design supply layers (bottom first). Or use baseID from title_read, plus digest for saved titles. Omitted fields persist. layers replaces all layers. Normalized centre x/y, width/height in 0–1, angle in degrees, delay/enter/exit in seconds, colors #RRGGBB. Set style.layerAspect to the design width divided by height to fit all added layers together. 0 follows the canvas. layerX/Y align within free space (0.5 centres). Image asset, picture and badges accept a supplied local image path or a key of the base title. sound is a built-in ID or none, or pass a local soundPath instead. Return the saved name. Only place separately when asked.",
        properties: [
            "name": .string, "baseID": .string, "digest": .string,
            "placement": .stringEnum(["main", "overlay"]), "duration": .number,
            "fields": .anyObject, "style": .object(properties: [
                "font": titleFont, "textColor": .string, "background": .string, "accent": .string,
                "layerAspect": .numberRange(minimum: 0, maximum: 20),
                "layerX": .numberRange(minimum: 0, maximum: 1), "layerY": .numberRange(minimum: 0, maximum: 1),
                "picture": .string, "fitPicture": .boolean,
                "pictureX": .numberRange(minimum: 0, maximum: 1), "pictureY": .numberRange(minimum: 0, maximum: 1),
                "pictureZoom": .numberRange(minimum: 1, maximum: 3), "badges": .anyObject, "noseX": .number, "noseY": .number,
                "noseScale": .number, "strength": .number, "fromRight": .boolean
            ], additionalProperties: false),
            "layers": .array(.object(properties: [
                "kind": .stringEnum(["text", "image", "box", "ellipse", "line", "star", "arrow", "heart"]),
                "text": .string, "asset": .string, "x": .number, "y": .number, "width": .number, "height": .number,
                "color": .string, "font": titleFont, "weight": .integer, "angle": .number,
                "opacity": .number, "radius": .number,
                "entrance": .stringEnum(["still", "fade", "pop", "rise", "slide", "wipe", "type", "scan", "spin"]),
                "delay": .number, "enter": .number, "exit": .number
            ], required: ["kind"], additionalProperties: false)),
            "sound": .string, "soundPath": .string, "volume": .numberRange(minimum: 0, maximum: 1), "muted": .boolean
        ], required: ["name"])

    private static let titleFont = AgentToolSchema.stringEnum(["modern", "serif", "rounded", "mono"])

    static let titlePlace = AgentToolSpec(
        name: "title_place", method: "title.place",
        description: "Place a saved title in the current timeline, only when requested. Use its exact id and digest. start in output seconds. Defaults to the saved placement. A main insert adds time, overlay must fit. Groups keep their saved roles. Optional revision guards against timeline changes.",
        properties: ["id": .string, "digest": .string, "start": .number,
                     "placement": .stringEnum(["main", "overlay"]), "revision": .string],
        required: ["id", "digest", "start"])
}
