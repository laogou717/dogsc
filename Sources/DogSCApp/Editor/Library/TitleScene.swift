import Foundation
import RecorderCore

/// Stable scene IDs and parameter keys travel with the project. Localise the
/// shelf and the inspector, never the keys in an already authored document.
enum TitleScene: String, Codable, CaseIterable, Identifiable, Sendable {
    case opening, typewriter, comic
    case profile, locationTag
    case chapter, bars, interference, blackout, countdown, ending
    case puzzled, insolent, notSure, stuck, caw, rolling, rewind, clowned
    case shieldUp, placard, notice, disclaim
    case holdThree, tapThree, thumbUp, twoCoins, keepIt, followMe
    case moment, flipTime, later

    var id: Self { self }

    enum Folder: String, CaseIterable, Identifiable, Sendable {
        case titles = "动态标题"
        case info = "人物与地点"
        case scenes = "场景与转场"
        case reaction = "接梗反应"
        case aside = "叠甲声明"
        case audience = "观众互动"
        case time = "时间跳切"

        var id: Self { self }
        var scenes: [TitleScene] {
            switch self {
            case .titles: [.opening, .typewriter, .comic]
            case .info: [.profile, .locationTag]
            case .scenes: [.chapter, .bars, .interference, .blackout, .countdown, .ending]
            case .reaction: [.puzzled, .insolent, .notSure, .stuck, .caw, .rolling, .rewind, .clowned]
            case .aside: [.shieldUp, .placard, .notice, .disclaim]
            case .audience: [.holdThree, .tapThree, .thumbUp, .twoCoins, .keepIt, .followMe]
            case .time: [.moment, .flipTime, .later]
            }
        }
    }

    struct Field: Identifiable, Sendable {
        let name: String
        let sample: String
        let limit: Int
        let digitsOnly: Bool
        let multiline: Bool

        var id: String { name }

        init(_ name: String, _ sample: String, _ limit: Int, digitsOnly: Bool = false, multiline: Bool = false) {
            self.name = name
            self.sample = sample
            self.limit = limit
            self.digitsOnly = digitsOnly
            self.multiline = multiline
        }

        func text(in properties: [String: AnimationPropertyValue]) -> String {
            if case let .string(value) = properties[name] { return value }
            return sample
        }

        func normalized(_ value: String) -> String {
            let line = value.replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: .newlines).joined(separator: multiline ? "\n" : " ")
            if digitsOnly {
                let digits = line.compactMap(\.wholeNumberValue).filter { $0 < 10 }.prefix(limit)
                return digits.isEmpty ? sample : digits.map(String.init).joined()
            }
            return String(line.prefix(limit))
        }
    }

    struct Definition: Sendable {
        let name: String
        let duration: TimeInterval
        let poster: TimeInterval
        let sound: String
        let fields: [Field]

        init(_ name: String, _ duration: TimeInterval, _ poster: TimeInterval, _ sound: String, _ fields: [Field]) {
            self.name = name
            self.duration = duration
            self.poster = poster
            self.sound = sound
            self.fields = fields
        }
    }

    var definition: Definition {
        switch self {
        case .opening:
            .init("山野片名", 4, 2.16, "山风、铅笔划线", [
                .init("片名", "去山那边", 6),
                .init("副标题", "Beyond the Ridge", 26),
                .init("系列名", "山野手记", 7),
                .init("期数", "01", 4)
            ])
        case .profile:
            .init("人物名条", 3.5, 1.83, "滑入、落位轻响", [
                .init("姓名", "阿白", 7),
                .init("身份", "本次领队  /  4 岁", 18)
            ])
        case .typewriter:
            .init("逐字敲入", 3.6, 2.73, "机械打字机、回车", [
                .init("内容", "它说，五分钟就到。", 15)
            ])
        case .later:
            .init("时间跳切", 2.8, 1.62, "快走表针、机械铃", [
                .init("时间", "两小时后", 6)
            ])
        case .comic:
            .init("弹跳大字", 2.6, 1.45, "弹簧、橡皮鼓点", [
                .init("内容", "还没到？！", 7)
            ])
        case .bars:
            .init("电视彩条", 0.8, 0.33, "短哔声、磁带底噪", [
                .init("附加文字", "", 18)
            ])
        case .chapter:
            .init("章节转场", 3.6, 1.94, "纸张铺开、印章落下", [
                .init("章节名", "寻找信号", 7),
                .init("章节编号", "02", 2),
                .init("章节标记", "CHAPTER", 13)
            ])
        case .interference:
            .init("信号中断", 1.8, 1.01, "电视雪花、失真杂音", [
                .init("提示文字", "信号中断", 8),
                .init("副标题", "NO SIGNAL", 14)
            ])
        case .blackout:
            .init("过黑场", 2.2, 1.14, "轻风转场", [
                .init("附加文字", "", 18)
            ])
        case .countdown:
            .init("胶片倒数", 3.3, 0.64, "放映机、倒数提示音", [
                .init("第一拍", "3", 3),
                .init("第二拍", "2", 3),
                .init("第三拍", "1", 3)
            ])
        case .locationTag:
            .init("地点标记", 3.5, 1.76, "定位脉冲、刻度转动", [
                .init("地点", "风口营地", 8),
                .init("描述", "海拔 2,860 米", 16)
            ])
        case .ending:
            .init("拍立得片尾", 4, 2.82, "相机快门、相纸出片", [
                .init("结束语", "下次，换我带路。", 13),
                .init("署名", "领队  阿白    /    摄影  老狗", 24),
                .init("片尾标记", "THE END", 13),
                .init("照片编号", "TRAIL NO. 01", 18)
            ])
        case .puzzled:
            .init("满头问号", 1.2, 0.76, "弹簧拐弯、两声轻弹", [
                .init("符号", "?", 1)
            ])
        case .insolent:
            .init("大胆", 1, 0.55, "惊堂木、锣声", [
                .init("大字", "大胆", 4)
            ])
        case .notSure:
            .init("你认真的？", 1.6, 1.14, "唱片急停、眨眼", [
                .init("反问", "你认真的？", 10)
            ])
        case .stuck:
            .init("当场宕机", 1.7, 1.24, "进度卡住、报错", [
                .init("进度提示", "正在理解…", 10),
                .init("加载提示", "正在努力加载", 12),
                .init("错误提示", "没有响应", 12),
                .init("窗口标题", "SYSTEM  /  01", 18)
            ])
        case .caw:
            .init("冷场乌鸦", 1.9, 1.1, "两声鸦叫、掠过", [
                .init("附加文字", "", 16)
            ])
        case .rolling:
            .init("笑不活了", 1.35, 0.86, "橡皮挤压、连环弹响", [
                .init("背景大字", "哈哈", 4)
            ])
        case .rewind:
            .init("撤回一下", 1.45, 0.88, "磁带倒转、按键刹停", [
                .init("暂停语", "等一下", 6),
                .init("倒带标记", "◀◀  REW", 10)
            ])
        case .clowned:
            .init("小丑竟是我", 1.65, 1.18, "鼻子弹出、玩具喇叭", [
                .init("自嘲", "小丑竟是我", 9)
            ])
        case .shieldUp:
            .init("先叠个甲", 2.1, 1.36, "盔甲闭合、金属撞击", [
                .init("标题", "先叠个甲", 7),
                .init("说明", "以下仅代表个人体验", 16)
            ])
        case .placard:
            .init("开个玩笑", 1.95, 1.07, "举牌、两下轻敲", [
                .init("手举牌", "刚才是开玩笑的", 10),
                .init("小字", "别当真呀", 10)
            ])
        case .notice:
            .init("严正声明", 2.55, 1.77, "翻页、划线、盖章", [
                .init("第一行", "以上发言，仅代表", 14),
                .init("第二行", "五秒前的我。", 12),
                .init("印章", "现已失效", 5),
                .init("标题", "严正声明", 9),
                .init("编号", "NO.  0005", 14)
            ])
        case .disclaim:
            .init("保命小标", 2.5, 1.4, "小盾牌、滑出", [
                .init("角标文字", "纯属调侃，请勿当真", 14)
            ])
        case .holdThree:
            .init("长按三连", 3.2, 2.16, "蓄力、三连爆点", [
                .init("长按提示", "长按一键三连", 9),
                .init("成功提示", "三连成功！", 10),
                .init("左侧按钮", "点赞", 4),
                .init("中间按钮", "投币", 4),
                .init("右侧按钮", "收藏", 4)
            ])
        case .tapThree:
            .init("轻点三连", 2.9, 2.09, "三下清脆按键", [
                .init("附加文字", "", 12)
            ])
        case .thumbUp:
            .init("点赞加一", 1.85, 0.95, "弹跳、爱心气泡", [
                .init("弹出文字", "+1", 4)
            ])
        case .twoCoins:
            .init("投两枚", 2.2, 0.942, "两枚硬币入盒", [
                .init("按钮文字", "投币", 4)
            ])
        case .keepIt:
            .init("收藏备用", 2.15, 1.45, "翻书、星星落袋", [
                .init("提示文字", "先收藏，慢慢看", 11)
            ])
        case .followMe:
            .init("关注提醒", 2.95, 1.93, "点按、铃铛轻响", [
                .init("昵称", "老狗", 9),
                .init("介绍", "一起研究好用的工具", 17),
                .init("按钮文字", "关注", 4),
                .init("完成文字", "已关注", 5)
            ])
        case .moment:
            .init("片刻之后", 1.85, 1.28, "机械表针、胶片咔嗒", [
                .init("时间文字", "片刻之后", 9)
            ])
        case .flipTime:
            .init("分钟翻牌", 2.2, 1.55, "翻页钟、停转落锁", [
                .init("数字（0–99）", "15", 2, digitsOnly: true),
                .init("单位", "分钟后", 5)
            ])
        }
    }

    /// Keep the original preset available in the inspector while making
    /// different takes of the same title distinguishable in the timeline.
    func timelineLabel(_ properties: [String: AnimationPropertyValue]) -> String {
        let spec = definition
        let fields = spec.fields
        let edited = fields.contains { properties[$0.name] != nil }
        guard edited else { return appLocalized(spec.name) }
        let value: String
        switch self {
        case .flipTime: value = fields.map { $0.text(in: properties) }.joined()
        case .countdown: value = fields.map { $0.text(in: properties) }.joined(separator: " · ")
        default:
            guard let first = fields.first, properties[first.name] != nil else { return appLocalized(spec.name) }
            value = first.text(in: properties)
        }
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? appLocalized(spec.name) : label
    }

    var isOverlay: Bool {
        switch self {
        case .opening, .profile, .typewriter, .comic, .locationTag, .disclaim,
             .holdThree, .tapThree, .thumbUp, .twoCoins, .keepIt, .followMe: true
        default: false
        }
    }

    /// A source thumbnail lacks the surrounding timeline's composited motion.
    /// Only sample one when the picture itself is part of the design.
    enum Background { case opaque, cutPhoto, liveVideo }

    func background(overlay: Bool) -> Background {
        switch self {
        case .chapter, .ending: .cutPhoto
        case .rewind: overlay ? .liveVideo : .cutPhoto
        case .blackout: overlay ? .liveVideo : .opaque
        default: isOverlay ? .liveVideo : .opaque
        }
    }

    var drawing: String {
        switch self {
        case .opening, .profile, .typewriter, .later, .comic, .bars, .chapter,
             .interference, .blackout, .countdown, .locationTag, .ending: "Scenery"
        case .puzzled, .insolent, .notSure, .stuck, .caw, .rolling, .rewind, .clowned: "Reactions"
        case .shieldUp, .placard, .notice, .disclaim: "Asides"
        case .holdThree, .tapThree, .thumbUp, .twoCoins, .keepIt, .followMe: "Audience"
        case .moment, .flipTime: "Time"
        }
    }

    var previewURL: URL { Self.resources.appendingPathComponent("Previews/\(rawValue).mp4") }
    var soundURL: URL { Self.resources.appendingPathComponent("Sounds/\(rawValue).m4a") }

    static let resources: URL = {
        let bundled = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("Support/TitleScenes")
        #if DEBUG
        if !FileManager.default.fileExists(atPath: bundled.path) {
            return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Resources/Support/TitleScenes")
        }
        #endif
        return bundled
    }()
}

extension AnimationClip {
    var titleScene: TitleScene? { titleSceneID.flatMap(TitleScene.init(rawValue:)) }
    var titleSceneLabel: String? { personalTitleName ?? titleScene?.timelineLabel(properties) }

    /// Extend the hold between entry and exit. Store the authored duration
    /// only on resize so a split, ripple or track transfer retains its phase.
    mutating func updateTitleSpan() {
        guard isDesignedTitle else { return }
        let end = timeOffset + timing.duration * playbackRate
        if let scene = titleScene {
            properties["dogscTitleSpan"] = end > scene.definition.duration + 0.000_001 ? .number(end) : nil
        } else {
            properties["dogscTitleSpan"] = .number(end)
        }
    }
}

extension InsertedMedia {
    var titleScene: TitleScene? { titleSceneID.flatMap(TitleScene.init(rawValue:)) }
    var isDesignedTitle: Bool { titleScene != nil || titleSceneID == TitleDesign.customID }
    var timelineLabel: String {
        if isDesignedTitle, case let .string(value) = properties[TitleDesign.nameKey] { return value }
        return titleScene?.timelineLabel(properties) ?? name
    }
}
