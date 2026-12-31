import Foundation
import RecorderCore

extension TitleDesign {
    /// Use identical code in the designer, personal gallery, project and
    /// exporter. Even the layer IDs and default strings are inert JSON.
    func page(duration: Double, overlay: Bool, still: String?, files: [String: Data]) throws -> Data {
        try check()
        guard duration.isFinite, duration > 0 else { throw TitleIssue.invalidTemplate }
        let background = scene?.background(overlay: overlay)
        let drawing = TitleScene.resources.appendingPathComponent("Drawing")
        func script(_ name: String) throws -> String {
            try String(contentsOf: drawing.appendingPathComponent(name + ".js"), encoding: .utf8)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func quoted<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
                .replacingOccurrences(of: "<", with: "\\u003c")
        }
        let spec = scene?.definition
        let names = (spec?.fields.map { ($0.name, $0.sample) } ?? []) + textLayers.map { ($0.key, $0.text) }
        let params = try names.map { try quoted($0.0) + ":" + quoted($0.1) }.joined(separator: ",")
        let anchor: Double = switch scene {
        case .profile, .holdThree, .tapThree, .thumbUp, .twoCoins, .keepIt, .followMe: 1
        case .disclaim: 0
        default: 0.5
        }
        let seeThrough = scene == .rewind && style.picture != nil ? false :
            (background.map { $0 == .liveVideo } ?? (style.background == nil))
        var images = ""
        if background == .cutPhoto, style.picture == nil, let still,
           still.hasPrefix("data:image/jpeg;base64,"), Data(base64Encoded: String(still.dropFirst(23))) != nil {
            images += "<img hidden id=\"frozen\" src=\"\(still)\">"
        }
        for key in imageKeys.sorted() {
            guard let data = files[key], key == EditorStickerLibrary.digest(data) + ".png" else {
                throw TitleIssue.missingAsset
            }
            images += "<img hidden id=\"\(key)\" src=\"data:image/png;base64,\(data.base64EncodedString())\">"
        }
        let seconds = spec?.duration ?? duration
        let source = """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="dogsc-duration" content="\(seconds)">
        <style>html,body,canvas{display:block;margin:0;width:100%;height:100%;overflow:hidden;background:transparent}</style>
        <script type="application/json" id="dogsc-params">{\(params)}</script>
        <script type="application/json" id="dogsc-design">\(try quoted(self))</script></head>
        <body>\(images)<canvas id="stage"></canvas><script>
        (() => {
        "use strict";
        const scene = {id:"\(sceneID)", duration:\(seconds), poster:\(spec?.poster ?? (seconds * 0.62)),
            anchor:\(anchor), overlay:\(seeThrough), fields:\(spec?.fields.count ?? 0)};
        \(try script("Canvas"))
        \(try script("Studio"))
        \(try scene.map { try script($0.drawing) } ?? "")
        const draw = \(scene?.rawValue ?? "drawBlank");
        \(try script("Playback"))
        })();
        </script></body></html>
        """
        return Data(source.utf8)
    }

    static func read(_ page: String, sceneID: String) throws -> Self {
        guard let range = try MotionSoundScore.jsonRange(id: "dogsc-design", in: page) else {
            // Pages from before the template editor already carry the stable scene ID.
            guard let scene = TitleScene(rawValue: sceneID) else { throw TitleIssue.invalidTemplate }
            return .init(scene: scene)
        }
        let design = try JSONDecoder().decode(Self.self, from: Data(page[range].utf8))
        guard design.sceneID == sceneID else { throw TitleIssue.invalidTemplate }
        try design.check()
        return design
    }

    static func frozenPicture(in html: String) -> String? {
        let tag = #"<img hidden id="frozen" src=""#
        guard let start = html.range(of: tag)?.upperBound,
              let end = html[start...].firstIndex(of: "\"") else { return nil }
        return String(html[start..<end])
    }

    func restoreImages(in html: String, to template: inout TitleTemplate) throws {
        for key in imageKeys {
            let tag = "<img hidden id=\"\(key)\" src=\"data:image/png;base64,"
            guard let start = html.range(of: tag)?.upperBound,
                  let end = html[start...].firstIndex(of: "\""),
                  let data = Data(base64Encoded: String(html[start..<end])),
                  try template.add(data, type: "png") == key else { throw TitleIssue.missingAsset }
        }
    }
}
