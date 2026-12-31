import Foundation
import RecorderCore

enum StickerCollection: String, CaseIterable, Identifiable, Sendable {
    case arrow, pointer, mark, line, number, chat, demo, fun, mine
    var id: String { rawValue }

    var name: String {
        switch self {
        case .arrow: "指示箭头"
        case .pointer: "鼠标指针"
        case .mark: "重点标记"
        case .line: "划线强调"
        case .number: "步骤编号"
        case .chat: "标注气泡"
        case .demo: "演示效果"
        case .fun: "趣味贴纸"
        case .mine: "我的贴图"
        }
    }

    var tags: String {
        switch self {
        case .arrow: "方向 指向 指示 arrow"
        case .pointer: "手势 光标 移动 点击 mouse cursor hand click"
        case .mark: "圈选 边框 矩形 圆形 重点 shape frame circle box"
        case .line: "线条 笔画 下划线 荧光笔 标记 highlight underline stroke"
        case .number: "数字 序号 编号 步骤 number step"
        case .chat: "提示 说明 标签 对话 文字 speech text bubble tip"
        case .demo: "放大镜 聚光 局部 柔化 突出 标识 镜头 blur spotlight focus"
        case .fun: "表情 图标 emoji sticker"
        case .mine: "上传 自定义 导入 import custom"
        }
    }

    var width: Double {
        switch self {
        case .arrow: 0.18
        case .pointer: 0.074
        case .mark: 0.20
        case .line: 0.23
        case .number: 0.070
        case .chat: 0.15
        case .demo: 0.095
        case .fun: 0.15
        case .mine: 0.22
        }
    }
}

/// Stable identifiers, independent of the UI language, list order and the
/// package path. A drag carries just this key, never a user-supplied file path.
enum StickerSymbol: String, CaseIterable, Sendable {
    case arrowFine, arrowStraight, arrowBold, arrowDashed, arrowBoth, arrowOutline
    case arrowUp, arrowFast, arrowArc, arrowBend, arrowLoop, arrowReturn
    case arrowWave, arrowSweep, arrowElbow, arrowDown, arrowTurn, arrowTrend
    case arrowFork, arrowRoute
    case pointer, click, pointerOutline, pointerBlue, textCursor, crosshair
    case hand, tap, point, grab, handRight, move
    case box, dashedBox, circle, corners, square, handles
    case dashedCircle, ring, locate, dots, star, heart
    case underline, dashes, marker, loop, doubleLine, dotted
    case scribble, wave, zigzag, swipe, pencil, pen
    case step1, step2, step3, tile1, tile2, tile3
    case ring1, ring2, ring3, index1, index2, index3
    case speech, message, speechOutline, conversation, quote, note
    case tip, like, question, idea, check, pin
    case magnifier, target, soften, inspect, pointAt, screenSearch
    case light, contrast, grid, highlight, dottedFrame, screen

    var info: (collection: StickerCollection, name: String, color: UInt32) {
        switch self {
        case .arrowFine: (.arrow, "斜向箭头", 0xF34B38)
        case .arrowStraight: (.arrow, "直线箭头", 0x2767E9)
        case .arrowBold: (.arrow, "粗箭头", 0xF34B38)
        case .arrowDashed: (.arrow, "虚线箭头", 0x2767E9)
        case .arrowBoth: (.arrow, "双向箭头", 0x191C22)
        case .arrowOutline: (.arrow, "描边箭头", 0xF34B38)
        case .arrowUp: (.arrow, "斜线箭头", 0x191C22)
        case .arrowFast: (.arrow, "加速箭头", 0xF4901A)
        case .arrowArc: (.arrow, "上弯箭头", 0xF34B38)
        case .arrowBend: (.arrow, "弧线箭头", 0xF4901A)
        case .arrowLoop: (.arrow, "环绕箭头", 0x2767E9)
        case .arrowReturn: (.arrow, "回转箭头", 0x2767E9)
        case .arrowWave: (.arrow, "波浪箭头", 0xF34B38)
        case .arrowSweep: (.arrow, "弧面箭头", 0xF34B38)
        case .arrowElbow: (.arrow, "直角箭头", 0x2767E9)
        case .arrowDown: (.arrow, "向下转折", 0xF34B38)
        case .arrowTurn: (.arrow, "双重转折", 0x7946E3)
        case .arrowTrend: (.arrow, "趋势箭头", 0x269E72)
        case .arrowFork: (.arrow, "分岔箭头", 0x2767E9)
        case .arrowRoute: (.arrow, "路径箭头", 0x2767E9)
        case .pointer: (.pointer, "经典指针", 0x191C22)
        case .click: (.pointer, "单击", 0x2767E9)
        case .pointerOutline: (.pointer, "空心指针", 0x191C22)
        case .pointerBlue: (.pointer, "彩色指针", 0x7946E3)
        case .textCursor: (.pointer, "文字输入", 0x191C22)
        case .crosshair: (.pointer, "瞄准", 0xF34B38)
        case .hand: (.pointer, "手形指针", 0x191C22)
        case .tap: (.pointer, "轻触", 0x2767E9)
        case .point: (.pointer, "指引", 0xF4901A)
        case .grab: (.pointer, "抓取", 0x191C22)
        case .handRight: (.pointer, "向右", 0x191C22)
        case .move: (.pointer, "移动", 0x2767E9)
        case .box: (.mark, "圆角矩形", 0xF34B38)
        case .dashedBox: (.mark, "虚线矩形", 0x2767E9)
        case .circle: (.mark, "椭圆", 0xF34B38)
        case .corners: (.mark, "四角框", 0xF34B38)
        case .square: (.mark, "圆角方框", 0x2767E9)
        case .handles: (.mark, "控制框", 0x2767E9)
        case .dashedCircle: (.mark, "虚线圆圈", 0x7946E3)
        case .ring: (.mark, "正圆", 0xF34B38)
        case .locate: (.mark, "定位", 0x2767E9)
        case .dots: (.mark, "点线圆圈", 0x269E72)
        case .star: (.mark, "星星", 0xF4901A)
        case .heart: (.mark, "爱心", 0xF34B38)
        case .underline: (.line, "重点下划线", 0xF34B38)
        case .dashes: (.line, "虚线", 0x2767E9)
        case .marker: (.line, "荧光笔划", 0xFFDC29)
        case .loop: (.line, "环形划线", 0xF34B38)
        case .doubleLine: (.line, "双下划线", 0xF34B38)
        case .dotted: (.line, "点线", 0x191C22)
        case .scribble: (.line, "手绘圈", 0xF34B38)
        case .wave: (.line, "波浪线", 0xF34B38)
        case .zigzag: (.line, "折线", 0x2767E9)
        case .swipe: (.line, "荧光笔", 0x269E72)
        case .pencil: (.line, "铅笔", 0xF4901A)
        case .pen: (.line, "钢笔", 0x2767E9)
        case .step1: (.number, "步骤一", 0x2767E9)
        case .step2: (.number, "步骤二", 0x2767E9)
        case .step3: (.number, "步骤三", 0x2767E9)
        case .tile1: (.number, "方形一", 0xF4901A)
        case .tile2: (.number, "方形二", 0xF4901A)
        case .tile3: (.number, "方形三", 0xF4901A)
        case .ring1: (.number, "描边一", 0x191C22)
        case .ring2: (.number, "描边二", 0x191C22)
        case .ring3: (.number, "描边三", 0x191C22)
        case .index1: (.number, "序号一", 0x7946E3)
        case .index2: (.number, "序号二", 0x7946E3)
        case .index3: (.number, "序号三", 0x7946E3)
        case .speech: (.chat, "圆形气泡", 0x7946E3)
        case .message: (.chat, "文本气泡", 0x2767E9)
        case .speechOutline: (.chat, "描边气泡", 0x191C22)
        case .conversation: (.chat, "对话气泡", 0x269E72)
        case .quote: (.chat, "引号", 0xF4901A)
        case .note: (.chat, "便签", 0xFFDC29)
        case .tip: (.chat, "提示", 0xF34B38)
        case .like: (.chat, "喜爱", 0xF34B38)
        case .question: (.chat, "问答", 0x7946E3)
        case .idea: (.chat, "灵感", 0xF4901A)
        case .check: (.chat, "确认", 0x269E72)
        case .pin: (.chat, "位置", 0xF34B38)
        case .magnifier: (.demo, "放大镜", 0x2767E9)
        case .target: (.demo, "聚光标记", 0x191C22)
        case .soften: (.demo, "柔化标记", 0x2767E9)
        case .inspect: (.demo, "局部放大标记", 0x7946E3)
        case .pointAt: (.demo, "指向", 0x2767E9)
        case .screenSearch: (.demo, "屏幕搜索", 0x191C22)
        case .light: (.demo, "提亮", 0xF4901A)
        case .contrast: (.demo, "对比", 0x2767E9)
        case .grid: (.demo, "取景框", 0x2767E9)
        case .highlight: (.demo, "局部突出标记", 0x7946E3)
        case .dottedFrame: (.demo, "虚线框", 0x191C22)
        case .screen: (.demo, "屏幕演示", 0x2767E9)
        }
    }

    var design: StickerDesign {
        var text: String?
        if info.collection == .number { text = (rawValue.hasPrefix("index") ? "0" : "") + rawValue.suffix(1) }
        if self == .message { text = appLocalized("提示") }
        if self == .note { text = appLocalized("重点") }
        return StickerDesign(symbol: rawValue, ink: .init(rgb24: info.color), text: text)
    }

    var usesDarkInk: Bool { info.color == 0x191C22 }
    var canMirror: Bool { [.pointer, .arrow, .line, .chat].contains(info.collection) }
    var canStretch: Bool { [.arrow, .line, .mark].contains(info.collection) }
    var width: Double {
        switch self {
        case .star, .heart, .locate, .pencil, .pen, .quote, .pin: 0.085
        case .message, .note: 0.21
        default: info.collection.width
        }
    }
}

struct StickerShelfItem: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case symbol(StickerSymbol)
        case ink(StickerInk.Kind, StickerInk.Style)
        case motif(String)
        case imported(String)
    }

    let id: String
    let name: String
    let collection: StickerCollection
    let source: Source
    var keywords = ""

    var drawingDesign: StickerDesign? {
        switch source {
        case let .symbol(symbol): symbol.design
        case let .ink(kind, style): kind.design(style)
        case .motif, .imported: nil
        }
    }

    var inkDesign: StickerDesign? {
        guard case .ink = source else { return nil }
        return drawingDesign
    }

    var title: String {
        if case let .ink(kind, style) = source { return appLocalized(kind.name) + " · " + appLocalized(style.name) }
        return collection == .mine ? name : appLocalized(name)
    }
    var width: Double {
        if case let .ink(kind, _) = source { return kind.defaultWidth }
        if case let .symbol(symbol) = source { return symbol.width }
        return collection.width
    }

    func matches(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
        guard !terms.isEmpty else { return true }
        let fields = [name, title, collection.name, appLocalized(collection.name), collection.tags, keywords, id].joined(separator: " ")
        return terms.allSatisfy { fields.localizedStandardContains(String($0)) }
    }
}

/// Only explicitly published items may be browsed or inserted. The symbol
/// renderer remains available for editable artwork already in a project.
@MainActor
struct StickerCatalog {
    static let current = StickerCatalog(
        builtins: StickerInk.Kind.allCases.flatMap { kind in
            StickerInk.Style.allCases.map { style in
                StickerShelfItem(id: kind.id(style), name: kind.name, collection: kind.collection,
                                 source: .ink(kind, style), keywords: style.name + " " + style.tags)
            }
        },
        common: [StickerInk.Kind.arrow.id(.minimal), StickerInk.Kind.underline.id(.sketch),
                 StickerInk.Kind.pointer.id(.gloss), StickerInk.Kind.focus.id(.minimal),
                 StickerInk.Kind.encircle.id(.sketch), StickerInk.Kind.steps.id(.gloss)]
    )

    let builtins: [StickerShelfItem]
    let byID: [String: StickerShelfItem]
    let common: [StickerShelfItem]
    let sections: [StickerCollection]

    init(builtins: [StickerShelfItem], common: [String] = []) {
        let byID = Dictionary(uniqueKeysWithValues: builtins.map { ($0.id, $0) })
        self.builtins = builtins
        self.byID = byID
        self.common = common.compactMap { byID[$0] }
        let available = Set(builtins.map(\.collection))
        sections = StickerCollection.allCases.filter { $0 == .mine || $0 == .demo || available.contains($0) }
    }
}

extension StickerInk.Style {
    var name: String {
        switch self {
        case .minimal: "极简"
        case .sketch: "手绘"
        case .gloss: "立体"
        }
    }

    var tags: String {
        switch self {
        case .minimal: "minimal clean 极简 蓝色"
        case .sketch: "hand drawn sketch brush doodle 笔触 涂鸦"
        case .gloss: "gloss 3d enamel 高光 紫色"
        }
    }
}

extension StickerInk.Kind {
    var initialRotation: Double { self == .arrow ? -18 : 0 }

    var name: String {
        switch self {
        case .arrow: "指示箭头"
        case .loopArrow: "回环箭头"
        case .pointer: "指针点击"
        case .focus: "聚焦框"
        case .encircle: "圈选重点"
        case .underline: "下划线"
        case .marker: "荧光笔"
        case .steps: "步骤编号"
        case .bubble: "提示气泡"
        }
    }

    var collection: StickerCollection {
        switch self {
        case .arrow, .loopArrow: .arrow
        case .pointer: .pointer
        case .focus, .encircle: .mark
        case .underline, .marker: .line
        case .steps: .number
        case .bubble: .chat
        }
    }

    func id(_ style: StickerInk.Style) -> String { rawValue + "." + style.rawValue }

    func design(_ style: StickerInk.Style) -> StickerDesign {
        let rgb: UInt32 = switch style {
        case .minimal: 0x1067e8
        case .sketch: self == .marker ? 0xffdc29 : 0xe94124
        case .gloss: 0x8252f7
        }
        let text: String? = switch self {
        case .steps: "1 2 3"
        case .bubble: appLocalized("点这里")
        default: nil
        }
        var design = StickerDesign(symbol: rawValue, ink: .init(rgb24: rgb), text: text)
        design.motion = StickerInk(self, style: style)
        return design
    }
}

extension StickerDesign {
    /// Keep the geometry, timing, text and any custom pen settings when switching
    /// styles. A setting still at its preset value follows the new brush.
    mutating func changeInkStyle(to style: StickerInk.Style) {
        guard let kind = inkKind, var pen = motion, pen.style != style else { return }
        let before = StickerInk(kind, style: pen.style), after = StickerInk(kind, style: style)
        if ink == kind.design(pen.style).ink { ink = kind.design(style).ink }
        if pen.stroke == before.stroke { pen.stroke = after.stroke }
        if pen.radius == before.radius { pen.radius = after.radius }
        if pen.head == before.head { pen.head = after.head }
        if pen.bend == before.bend { pen.bend = after.bend }
        pen.style = style
        motion = pen
    }

    var supportsMirror: Bool {
        if let inkKind { return inkKind == .underline || inkKind == .marker }
        return StickerSymbol(rawValue: symbol)?.canMirror == true
    }
}
