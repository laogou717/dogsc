import SwiftUI

/// Settings → 快捷键: the editor's real shortcuts, read-only.
struct AppSettingsShortcutsPage: View {
    private struct Entry: Identifiable {
        let action: String
        let keys: [String]
        var id: String { action }
    }

    private let groups: [(String, [Entry])] = [
        ("播放", [
            Entry(action: "播放 / 暂停", keys: ["空格"]),
            Entry(action: "逐帧", keys: ["←", "→"]),
            Entry(action: "前后移动 5 帧", keys: ["⇧←", "⇧→"]),
        ]),
        ("剪辑", [
            Entry(action: "选择 / 切割工具", keys: ["A", "B"]),
            Entry(action: "在播放头切开", keys: ["S"]),
            Entry(action: "波纹删除前 / 后", keys: ["Q", "W"]),
            Entry(action: "删除选中项", keys: ["D", "Delete"]),
            Entry(action: "复制 / 粘贴效果片段", keys: ["⌘C", "⌘V"]),
            Entry(action: "粘贴属性", keys: ["⌘⇧V"]),
        ]),
        ("通用", [
            Entry(action: "让 AI 修改", keys: ["⌘K"]),
            Entry(action: "导出", keys: ["⌘E"]),
            Entry(action: "导出选中的主片段", keys: ["⌥X"]),
            Entry(action: "撤销 / 重做", keys: ["⌘Z", "⌘⇧Z"]),
            Entry(action: "显示 / 隐藏素材面板", keys: ["⌥⌘L"]),
            Entry(action: "导入录屏项目", keys: ["⌥⌘I"]),
            Entry(action: "快捷键速查", keys: ["⌘/"]),
            Entry(action: "设置", keys: ["⌘,"]),
        ]),
    ]

    var body: some View {
        SettingsPageHeader(title: "快捷键", lead: "编辑器里最常用的操作")
        ForEach(groups, id: \.0) { title, entries in
            SettingsGroup(title) {
                ForEach(entries) { entry in
                    SettingsRow(entry.action, last: entry.id == entries.last?.id) {
                        HStack(spacing: 4) {
                            ForEach(entry.keys, id: \.self) { SettingsKeyCap(key: $0) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(entry.keys.map(appLocalized).joined(separator: " "))
                    }
                }
            }
        }
    }
}
