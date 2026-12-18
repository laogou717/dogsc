import AppKit
import SwiftUI

/// A single searchable reference for the sheet and the settings page.
struct EditorShortcutReference: View {
    @State private var query = ""

    private struct Entry: Identifiable {
        var id: String { keys }
        let keys: String
        let action: String
    }

    private struct Group {
        let title: String
        let icon: AppLineIcon.Kind
        let entries: [Entry]
    }

    private static let groups: [Group] = [
        Group(title: "剪辑", icon: .scissors, entries: [
            Entry(keys: "S", action: "在播放头切开片段"),
            Entry(keys: "M", action: "在播放头添加或移除录制标记"),
            Entry(keys: "D / Delete", action: "删除当前选中项"),
            Entry(keys: "Q", action: "向前修剪，移除播放头前的部分"),
            Entry(keys: "W", action: "向后修剪，移除播放头后的部分"),
            Entry(keys: "A / B / H", action: "选择 / 切割 / 平移时间线"),
            Entry(keys: "N", action: "开启或关闭吸附"),
            Entry(keys: "F", action: "显示完整时间线"),
            Entry(keys: "← ↑ ↓ →（裁切）", action: "按像素移动选区，按住 ⇧ 移动 10 像素"),
            Entry(keys: "空格（裁切）", action: "预览选区，再按继续裁切"),
            Entry(keys: "拖动中按 ⌥ / ⌘", action: "临时关闭吸附"),
            Entry(keys: "⇧ / ⌘ 点击主片段", action: "连续选择 / 增减选择主片段"),
            Entry(keys: "⌥ 点击主片段", action: "在点击处直接切分"),
            Entry(keys: "悬停剪切缝", action: "合并或还原该处剪切"),
        ]),
        Group(title: "播放与浏览", icon: .play, entries: [
            Entry(keys: "空格", action: "播放 / 暂停"),
            Entry(keys: "⇧⌘F", action: "专注预览，按 Esc 返回"),
            Entry(keys: "↑ / ↓", action: "上一个 / 下一个剪辑点"),
            Entry(keys: "← / →", action: "向前 / 向后移动 1 帧"),
            Entry(keys: "Shift + ← / →", action: "向前 / 向后移动 5 帧"),
            Entry(keys: "悬停时间线", action: "预览所指帧，不移动播放头"),
            Entry(keys: "拖动总览条", action: "快速定位播放头与可视范围"),
            Entry(keys: "滚轮 / 捏合", action: "以指针为锚缩放时间线"),
        ]),
        Group(title: "运镜与轨道", icon: .layers, entries: [
            Entry(keys: "⌘D", action: "在所选片段后制作副本"),
            Entry(keys: "⌘C / ⌘X", action: "复制 / 剪切所选片段"),
            Entry(keys: "⌘V", action: "在指针或播放头位置粘贴片段"),
            Entry(keys: "⌘⇧V", action: "向选中的同类组件粘贴属性，保留位置与时长"),
            Entry(keys: "拖动缩放轨空白", action: "创建缩放片段"),
            Entry(keys: "拖动运动轨空白", action: "创建屏幕 3D / 摄像运动"),
            Entry(keys: "双击同步轨空白", action: "添加摄像头同步点"),
        ]),
        Group(title: "通用", icon: .keyboard, entries: [
            Entry(keys: "⌘Z", action: "撤销"),
            Entry(keys: "⌘⇧Z", action: "重做"),
            Entry(keys: "⌘O", action: "打开项目"),
            Entry(keys: "⌘E", action: "导出成片"),
            Entry(keys: "⌥X", action: "导出选中的主片段范围"),
            Entry(keys: "⌥⌘L", action: "显示 / 隐藏素材面板"),
            Entry(keys: "⌥⌘I", action: "导入录屏项目"),
            Entry(keys: "⌘F", action: "在素材面板搜索"),
            Entry(keys: "⌘/", action: "快捷键速查"),
            Entry(keys: "⌘,", action: "设置"),
            Entry(keys: "⌘K", action: "让 AI 修改…"),
            Entry(keys: "⌘[", action: "返回上一级设置"),
            Entry(keys: "⌘V（画布）", action: "粘贴剪贴板图片为贴图"),
            Entry(keys: "双击分栏柄", action: "恢复面板默认尺寸"),
            Entry(keys: "Esc", action: "取消裁切 / 中止时间线拖动"),
        ]),
        Group(title: "录制取景", icon: .record, entries: [
            Entry(keys: "Tab / ⇧Tab", action: "换选可见窗口，按回车确认"),
            Entry(keys: "1 / 2 / 3 / 4 / 5", action: "自由 / 横屏 / 正方形 / 竖屏 / 4∶3"),
            Entry(keys: "R", action: "清空录制选区"),
            Entry(keys: "⌥ 拖动", action: "从选区内部重新框选"),
            Entry(keys: "← ↑ ↓ →", action: "按像素移动选区，按住 ⇧ 移动 10 像素"),
            Entry(keys: "Esc", action: "撤回当前拖动，再按退出取景"),
            Entry(keys: "⌃⌥M", action: "录制时添加标记"),
        ]),
    ]

    private var results: [Group] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return Self.groups }
        return Self.groups.compactMap { group in
            if appLocalized(group.title).localizedStandardContains(term) { return group }
            let entries = group.entries.filter { entry in
                appLocalized(entry.keys).localizedStandardContains(term)
                    || appLocalized(entry.action).localizedStandardContains(term)
            }
            return entries.isEmpty ? nil : Group(title: group.title, icon: group.icon, entries: entries)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                AppLineIcon(kind: .search, size: 15)
                TextField(appLocalized("搜索快捷键或操作"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.appUI(size: 13))
                    .foregroundStyle(EditorTheme.primaryText)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        AppLineIcon(kind: .close, size: 13).frame(width: 20, height: 20)
                    }
                    .buttonStyle(.editorToolbarPress)
                    .accessibilityLabel(appLocalized("清除搜索"))
                }
            }
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            let matches = results
            if matches.isEmpty {
                Text(appLocalized("没有匹配的快捷键"))
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .padding(.top, 20)
            }
            ForEach(matches, id: \.title) { group in
                SettingsGroup(group.title, icon: group.icon) {
                    VStack(spacing: 0) {
                        ForEach(group.entries) { entry in
                            HStack(spacing: 12) {
                                Text(appLocalized(entry.action))
                                    .font(.appUI(size: 13))
                                    .foregroundStyle(EditorTheme.bodyText)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                SettingsKeyCap(key: entry.keys)
                            }
                            .frame(minHeight: 34)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }
}

struct EditorShortcutCheatsheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AppLineIcon(kind: .keyboard, size: 18)
                Text(appLocalized("快捷键速查"))
                    .font(.appUI(size: 15, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { AppLineIcon(kind: .close, size: 14) }
                    .buttonStyle(.editorDismissIcon)
                    .keyboardShortcut(.cancelAction)
                    .help(appLocalized("关闭"))
                    .accessibilityLabel(appLocalized("关闭快捷键速查"))
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            .foregroundStyle(EditorTheme.primaryText)
            ScrollView {
                EditorShortcutReference()
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
            }
        }
        .frame(width: 484, height: 506)
        .background(EditorTheme.panelSurface)
        .appControlFocusAppearance()
        .onExitCommand { dismiss() }
    }
}
