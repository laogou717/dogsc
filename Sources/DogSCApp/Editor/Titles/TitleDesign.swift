import Foundation
import RecorderCore

/// Template artwork is data. The application supplies the renderer. Text values
/// live on the occurrence so that editing a line doesn't rewrite a page or PNG.
struct TitleDesign: Codable, Equatable, Sendable {
    static let customID = "studio"
    static let nameKey = "dogscTitleName"
    var scene: TitleScene?
    var style = Style()
    var layers: [Layer] = []

    struct Style: Codable, Equatable, Sendable {
        var font: Font?
        var textColor: HexColor?
        var background: HexColor?
        var accent: HexColor?
        var picture: String?
        var fitPicture: Bool?
        var pictureX: Double?
        var pictureY: Double?
        var pictureZoom: Double?
        /// When set, all added layers share this reference canvas. The
        /// scene's own artwork and background continue filling the output.
        var layerAspect: Double?
        var layerX: Double?
        var layerY: Double?
        var badges: [String: String] = [:]
        var noseX = 0.5
        var noseY = 0.59
        var noseScale = 1.0
        var strength = 1.0
        var fromRight = false

        var referenceAspect: Double? {
            guard let layerAspect, (0.05...20).contains(layerAspect) else { return nil }
            return layerAspect
        }

        // Match the canvas transform in Studio.js so selection and corner
        // dragging stay on the drawing, including in off-centre compositions.
        func layerFrame(in size: CGSize) -> CGRect {
            guard let aspect = referenceAspect else { return CGRect(origin: .zero, size: size) }
            let w = min(size.width, size.height * aspect)
            let h = min(size.height, size.width / aspect)
            return CGRect(x: (size.width - w) * (layerX ?? 0.5), y: (size.height - h) * (layerY ?? 0.5),
                          width: w, height: h)
        }
    }

    enum Font: String, CaseIterable, Codable, Sendable {
        case modern, serif, rounded, mono
        var title: String {
            switch self {
            case .modern: "黑体"
            case .serif: "宋体"
            case .rounded: "圆体"
            case .mono: "等宽"
            }
        }
    }

    enum Kind: String, Codable, Sendable { case text, image, box, ellipse, line, star, arrow, heart }

    enum Entrance: String, CaseIterable, Codable, Sendable {
        case still, fade, pop, rise, slide, wipe, type, scan, spin
        var title: String {
            switch self {
            case .still: "无"
            case .fade: "淡入"
            case .pop: "弹出"
            case .rise: "上浮"
            case .slide: "滑入"
            case .wipe: "展开"
            case .type: "逐字"
            case .scan: "扫光"
            case .spin: "旋入"
            }
        }
    }

    /// Positions and frames are fractions of the viewport. Text and images are
    /// fitted inside that frame at draw time, including on portrait canvases.
    struct Layer: Codable, Equatable, Sendable, Identifiable {
        var id = UUID()
        var kind: Kind
        var text = ""
        var asset: String?
        var x = 0.5
        var y = 0.5
        var width = 0.74
        var height = 0.17
        var color = HexColor.white
        var font = Font.modern
        var weight = 800
        var angle = 0.0
        var opacity = 1.0
        var radius = 0.18
        var entrance = Entrance.rise
        var delay = 0.0
        var enter = 0.42
        var exit = 0.25

        var key: String { "title-" + id.uuidString }
        var label: String {
            switch kind {
            case .text: text.isEmpty ? appLocalized("文字") : text
            case .image: appLocalized("图片")
            case .box: appLocalized("矩形")
            case .ellipse: appLocalized("椭圆")
            case .line: appLocalized("线条")
            case .star: appLocalized("星星")
            case .heart: appLocalized("爱心")
            case .arrow: appLocalized("箭头")
            }
        }

        static func make(_ kind: Kind) -> Self {
            switch kind {
            case .text: Self(kind: .text, text: appLocalized("输入标题"))
            case .image: Self(kind: kind, width: 0.35, height: 0.35, entrance: .pop)
            case .box: Self(kind: kind, width: 0.52, height: 0.19, color: .init(rgb24: 0x145ED0), entrance: .wipe)
            case .line: Self(kind: kind, y: 0.62, width: 0.44, height: 0.014,
                             color: .init(rgb24: 0x58B9FF), entrance: .wipe)
            default: Self(kind: kind, width: 0.2, height: 0.2, color: .init(rgb24: 0xFFCA52), entrance: .pop)
            }
        }
    }

    var sceneID: String { scene?.rawValue ?? Self.customID }
    var imageKeys: Set<String> { Set(layers.compactMap(\.asset) + [style.picture].compactMap { $0 } + style.badges.values) }
    var textLayers: [Layer] { layers.filter { $0.kind == .text } }

    func check() throws {
        guard Set(style.badges.keys).isSubset(of: ["0", "1", "2"]), layers.count <= 32, Set(layers.map(\.id)).count == layers.count,
              (0...1).contains(style.pictureX ?? 0.5), (0...1).contains(style.pictureY ?? 0.5),
              (1...3).contains(style.pictureZoom ?? 1),
              (style.layerAspect ?? 0) == 0 || style.referenceAspect != nil,
              (0...1).contains(style.layerX ?? 0.5), (0...1).contains(style.layerY ?? 0.5),
              (0...1).contains(style.noseX), (0...1).contains(style.noseY),
              (0...2).contains(style.noseScale), (0...2).contains(style.strength)
        else { throw TitleIssue.invalidTemplate }
        for layer in layers {
            guard (0...1).contains(layer.x), (0...1).contains(layer.y),
                  (0.002...1).contains(layer.width), (0.002...1).contains(layer.height),
                  (0...1).contains(layer.opacity), (0...0.5).contains(layer.radius),
                  (100...900).contains(layer.weight), (-180...180).contains(layer.angle),
                  (0...600).contains(layer.delay), (0...10).contains(layer.enter), (0...10).contains(layer.exit),
                  layer.text.count <= 160, layer.text.utf8.count <= 2048,
                  (layer.kind == .image) == (layer.asset != nil)
            else { throw TitleIssue.invalidTemplate }
        }
    }
}

extension TitleScene {
    var canTintBackground: Bool { [.clowned, .puzzled, .insolent, .rolling, .moment, .flipTime].contains(self) }
    var portraitSlot: Bool { self == .puzzled || self == .clowned }
    var avatarSlot: Bool { self == .profile || self == .followMe }
    var hasPhotograph: Bool { [.chapter, .ending, .rewind].contains(self) }
    var hasPicture: Bool { portraitSlot || avatarSlot || hasPhotograph || self == .holdThree || self == .tapThree }

    var intensityLabel: String? {
        switch self {
        case .bars, .interference, .rewind: "噪点强度"
        case .insolent: "震动强度"
        default: nil
        }
    }
}

extension AnimationClip {
    var isDesignedTitle: Bool { titleScene != nil || titleSceneID == TitleDesign.customID }
    var personalTitleName: String? {
        guard isDesignedTitle, case let .string(name) = properties[TitleDesign.nameKey] else { return nil }
        return name
    }
}
