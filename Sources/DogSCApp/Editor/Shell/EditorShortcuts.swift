import AppKit
import SwiftUI

/// Physical keys keep working with a Chinese input source. The settings
/// recorder, on-screen hints and event routers all consume this same map.
enum EditorShortcutAction: String, CaseIterable, Identifiable {
    case split, marker, remove, trimBefore, trimAfter, select, blade, hand, snap, fit
    case play, focus, previousFrame, nextFrame, backFive, forwardFive, previousCut, nextCut
    case duplicate, copy, cut, paste, pasteAttributes, exportSelection

    var id: String { rawValue }
    var title: String {
        switch self {
        case .split: "在播放头切开片段"
        case .marker: "在播放头添加或移除录制标记"
        case .remove: "删除当前选中项"
        case .trimBefore: "向前修剪，移除播放头前的部分"
        case .trimAfter: "向后修剪，移除播放头后的部分"
        case .select: "选择工具"
        case .blade: "切割工具"
        case .hand: "平移时间线"
        case .snap: "开启或关闭吸附"
        case .fit: "显示完整时间线"
        case .play: "播放 / 暂停"
        case .focus: "专注预览，按 Esc 返回"
        case .previousFrame: "后退 1 帧"
        case .nextFrame: "前进 1 帧"
        case .backFive: "后退 5 帧"
        case .forwardFive: "前进 5 帧"
        case .previousCut: "上一个剪辑点"
        case .nextCut: "下一个剪辑点"
        case .duplicate: "在所选片段后制作副本"
        case .copy: "复制所选片段"
        case .cut: "剪切所选片段"
        case .paste: "在指针或播放头位置粘贴片段"
        case .pasteAttributes: "选择要粘贴的属性，保留同类片段的时间和素材"
        case .exportSelection: "导出选中的主片段范围"
        }
    }

    var standard: EditorKeyChord {
        switch self {
        case .split: .init(1)
        case .marker: .unassigned
        case .remove: .init(2)
        case .trimBefore: .init(12)
        case .trimAfter: .init(13)
        case .select: .init(0)
        case .blade: .init(11)
        case .hand: .init(4)
        case .fit: .init(3)
        case .snap: .init(45)
        case .play: .init(49)
        case .focus: .init(3, [.command, .shift])
        case .previousFrame: .init(123)
        case .nextFrame: .init(124)
        case .backFive: .init(123, .shift)
        case .forwardFive: .init(124, .shift)
        case .previousCut: .init(126)
        case .nextCut: .init(125)
        case .duplicate: .init(2, .command)
        case .copy: .init(8, .command)
        case .cut: .init(7, .command)
        case .paste: .init(9, .command)
        case .pasteAttributes: .init(9, [.command, .option])
        case .exportSelection: .init(7, .option)
        }
    }

    var frameStep: Int? {
        switch self {
        case .previousFrame: -1
        case .nextFrame: 1
        case .backFive: -5
        case .forwardFive: 5
        default: nil
        }
    }
}

struct EditorKeyChord: Codable, Hashable {
    /// Outside the macOS virtual key range. Never matched, recorded or persisted.
    static let unassigned = EditorKeyChord(.max)
    let code: UInt16
    private let flags: UInt
    var modifiers: NSEvent.ModifierFlags { .init(rawValue: flags) }
    static let mask: NSEvent.ModifierFlags = [.command, .option, .shift, .control]

    init(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
        self.code = code
        self.flags = modifiers.intersection(Self.mask).rawValue
    }

    init(_ event: NSEvent) { self.init(event.keyCode, event.modifierFlags) }

    private static let keys: [UInt16: String] = [
        0:"A", 1:"S", 2:"D", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 8:"C", 9:"V",
        11:"B", 12:"Q", 13:"W", 14:"E", 15:"R", 16:"Y", 17:"T", 18:"1", 19:"2", 20:"3",
        21:"4", 22:"6", 23:"5", 24:"=", 25:"9", 26:"7", 27:"-", 28:"8", 29:"0", 30:"]",
        31:"O", 32:"U", 33:"[", 34:"I", 35:"P", 37:"L", 38:"J", 39:"'", 40:"K", 41:";",
        42:"\\", 43:",", 44:"/", 45:"N", 46:"M", 47:".", 49:"空格", 50:"\u{60}",
        123:"←", 124:"→", 125:"↓", 126:"↑"
    ]
    private static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    private var functionIndex: Int? { Self.functionKeys.firstIndex(of: code) }
    private var keyName: String? { Self.keys[code] ?? functionIndex.map { "F\($0 + 1)" } }

    var isAvailableKey: Bool { keyName != nil && modifiers.subtracting(Self.mask).isEmpty }
    var label: String {
        if self == .unassigned { return appLocalized("未设置") }
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + appLocalized(keyName ?? "?")
    }

    var shortcut: KeyboardShortcut? {
        var mask: EventModifiers = []
        if modifiers.contains(.control) { mask.insert(.control) }
        if modifiers.contains(.option) { mask.insert(.option) }
        if modifiers.contains(.shift) { mask.insert(.shift) }
        if modifiers.contains(.command) { mask.insert(.command) }
        let key: KeyEquivalent
        switch code {
        case 49: key = .space
        case 123: key = .leftArrow
        case 124: key = .rightArrow
        case 125: key = .downArrow
        case 126: key = .upArrow
        default:
            if let index = functionIndex, let scalar = UnicodeScalar(NSF1FunctionKey + index) {
                key = KeyEquivalent(Character(scalar))
            } else {
                guard let text = Self.keys[code], text.count == 1, let c = text.lowercased().first else { return nil }
                key = KeyEquivalent(c)
            }
        }
        return KeyboardShortcut(key, modifiers: mask)
    }
}

@MainActor @Observable
final class EditorShortcutMap {
    static let shared = EditorShortcutMap(defaults: .standard)
    private static let key = "editor.keyboard.shortcuts.v1"
    private let defaults: UserDefaults
    private var custom: [EditorShortcutAction: EditorKeyChord] = [:]
    var hasChanges: Bool { !custom.isEmpty }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.key),
              let stored = try? JSONDecoder().decode([String: EditorKeyChord].self, from: data) else { return }
        let valid = EditorShortcutAction.allCases.compactMap { action -> (EditorShortcutAction, EditorKeyChord)? in
            guard let key = stored[action.rawValue], key.isAvailableKey, !Self.reserved.contains(key),
                  key != action.standard else { return nil }
            return (action, key)
        }
        // A new menu command can reclaim a custom key. Restoring the former
        // owner's default may displace a second binding. Resolve only that
        // chain, preserving independent overrides and valid key exchanges.
        var overrides = Dictionary(uniqueKeysWithValues: valid)
        while !overrides.isEmpty {
            let bindings = EditorShortcutAction.allCases.map { overrides[$0] ?? $0.standard }
            let uses = Dictionary(grouping: bindings, by: { $0 })
            let remaining = overrides.filter { uses[$0.value]?.count == 1 }
            if remaining.count == overrides.count { break }
            overrides = remaining
        }
        custom = overrides
    }

    subscript(_ action: EditorShortcutAction) -> EditorKeyChord { custom[action] ?? action.standard }

    // A secondary chord is available only while the command still uses its
    // default and the user hasn't assigned that chord to another command.
    private static let alternatives: [EditorShortcutAction: EditorKeyChord] = [
        .copy: .init(8, .control),
        .pasteAttributes: .init(9, [.command, .shift])
    ]

    func shortcutLabel(for command: EditorShortcutAction) -> String {
        let primary = self[command].label
        if let alternate = Self.alternatives[command], action(for: alternate) == command,
           alternate != self[command] {
            return primary + " / " + alternate.label
        }
        return command == .remove ? primary + " / Delete" : primary
    }

    var keyboardTrackHelp: String {
        String(format: appLocalized("选中提示后可拖动两端，或用 %@、%@ 修剪，%@ 分割，%@ 删除。"),
               self[.trimBefore].label, self[.trimAfter].label, self[.split].label, self[.remove].label)
    }

    var skimmingHelp: String {
        String(format: appLocalized("扫视已开启。指针只预览画面，%@、%@、%@ 在播放头处剪辑"),
               self[.split].label, self[.trimBefore].label, self[.trimAfter].label)
    }

    func action(for chord: EditorKeyChord) -> EditorShortcutAction? {
        guard chord != .unassigned else { return nil }
        if let action = EditorShortcutAction.allCases.first(where: { self[$0] == chord }) { return action }
        for (action, alternate) in Self.alternatives where alternate == chord && custom[action] == nil {
            return action
        }
        if chord == EditorKeyChord(51) || chord == EditorKeyChord(117) { return .remove }
        return nil
    }

    func action(for event: NSEvent) -> EditorShortcutAction? { action(for: EditorKeyChord(event)) }

    // macOS / app menu commands, recording marker and inspector navigation.
    private static let reserved: Set<EditorKeyChord> = {
        var keys = Set([0, 1, 3, 4, 6, 12, 13, 14, 31, 40, 43, 44, 45, 49, 50, 29, 46, 30, 33, 47]
            .map { EditorKeyChord($0, .command) })
        for code: UInt16 in [6, 12, 20, 21, 23, 45] {
            keys.insert(.init(code, [.command, .shift]))
        }
        keys.formUnion([.init(34, [.command, .option]), .init(37, [.command, .option]),
                        .init(46, [.control, .option]), .init(49, .control),
                        .init(3, [.command, .control]), .init(49, [.command, .control]),
                        .init(123, .control), .init(124, .control), .init(125, .control), .init(126, .control)])
        return keys
    }()

    @discardableResult
    func assign(_ chord: EditorKeyChord, to action: EditorShortcutAction) -> String? {
        let clear = action.standard == .unassigned && (chord == .init(51) || chord == .init(117))
        guard clear || (chord.isAvailableKey && !Self.reserved.contains(chord)) else {
            return appLocalized("这个按键由系统或菜单使用，请换一个组合")
        }
        if let conflict = EditorShortcutAction.allCases.first(where: { $0 != action && self[$0] == chord }) {
            return String(format: appLocalized("已用于「%@」，请换一个组合"), appLocalized(conflict.title))
        }
        custom[action] = clear || chord == action.standard ? nil : chord
        if custom.isEmpty { resetAll() }
        else {
            let pairs = custom.map { ($0.key.rawValue, $0.value) }
            if let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: pairs)) {
                defaults.set(data, forKey: Self.key)
            }
        }
        return nil
    }

    func resetAll() {
        custom = [:]
        defaults.removeObject(forKey: Self.key)
    }
}
