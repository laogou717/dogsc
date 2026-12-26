import AppKit
import SwiftUI

/// A single searchable reference for the sheet and the settings page.
struct EditorShortcutReference: View {
    var shortcuts = EditorShortcutMap.shared
    @State private var query = ""
    @State private var recording: EditorShortcutAction?
    @State private var error: String?

    private struct Entry: Identifiable {
        var id: String { command?.rawValue ?? action }
        let keys: String
        let action: String
        let command: EditorShortcutAction?

        init(keys: String, action: String) {
            self.keys = keys
            self.action = action
            command = nil
        }

        init(_ command: EditorShortcutAction) {
            self.command = command
            self.keys = ""
            self.action = command.title
        }

        @MainActor func label(_ shortcuts: EditorShortcutMap) -> String {
            guard let command else { return appLocalized(keys) }
            return shortcuts[command].label + (command == .remove ? " / Delete" : "")
        }
    }

    private struct Group {
        let title: String
        let icon: AppLineIcon.Kind
        let entries: [Entry]
    }

    private static let groups: [Group] = [
        Group(title: "剪辑", icon: .scissors, entries: [
            Entry(.split), Entry(.marker), Entry(.remove), Entry(.trimBefore), Entry(.trimAfter),
            Entry(.select), Entry(.blade), Entry(.hand), Entry(.snap), Entry(.fit),
            Entry(keys: "拖动时间尺上方的留白", action: "框选片段，横拖刻度可定位播放头"),
            Entry(keys: "⌥ 点击或拖动标记", action: "展开为范围"),
            Entry(keys: "双击范围标记", action: "编辑标记名称"),
            Entry(keys: "← ↑ ↓ →（裁切）", action: "按像素移动选区，按住 ⇧ 移动 10 像素"),
            Entry(keys: "空格（裁切）", action: "预览选区，再按继续裁切"),
            Entry(keys: "拖动中按 ⌥ / ⌘", action: "临时关闭吸附"),
            Entry(keys: "⇧ / ⌘ 点击主片段", action: "连续选择 / 增减选择主片段"),
            Entry(keys: "⌥ 点击主片段", action: "在点击处直接切分"),
            Entry(keys: "悬停剪切缝", action: "合并或还原该处剪切"),
        ]),
        Group(title: "播放与浏览", icon: .play, entries: [
            Entry(.play), Entry(.focus), Entry(.previousCut), Entry(.nextCut),
            Entry(.previousFrame), Entry(.nextFrame), Entry(.backFive), Entry(.forwardFive),
            Entry(keys: "悬停时间线", action: "预览所指帧，不移动播放头"),
            Entry(keys: "拖动总览条", action: "快速定位播放头与可视范围"),
            Entry(keys: "滚轮 / 捏合", action: "以指针为锚缩放时间线"),
        ]),
        Group(title: "运镜与轨道", icon: .layers, entries: [
            Entry(.duplicate), Entry(.copy), Entry(.cut), Entry(.paste), Entry(.pasteAttributes),
            Entry(keys: "拖动缩放轨空白", action: "创建缩放片段"),
            Entry(keys: "拖动运动轨空白", action: "创建屏幕 3D / 摄像运动"),
            Entry(keys: "双击同步轨空白", action: "添加摄像头同步点"),
        ]),
        Group(title: "通用", icon: .keyboard, entries: [
            Entry(keys: "⌘Z", action: "撤销"),
            Entry(keys: "⌘⇧Z", action: "重做"),
            Entry(keys: "⌘O", action: "打开项目"),
            Entry(keys: "⌘E", action: "导出成片"),
            Entry(.exportSelection),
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
                entry.label(shortcuts).localizedStandardContains(term)
                    || appLocalized(entry.action).localizedStandardContains(term)
            }
            return entries.isEmpty ? nil : Group(title: group.title, icon: group.icon, entries: entries)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                AppLineIcon(kind: .search, size: 15)
                EditorPromptField(title: appLocalized("搜索快捷键或操作"), text: $query)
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

            HStack(spacing: 8) {
                Text(appLocalized("点击按键可更改快捷键，按 Esc 取消"))
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.secondaryText)
                Spacer(minLength: 0)
                Button(appLocalized("恢复默认")) {
                    recording = nil
                    error = nil
                    shortcuts.resetAll()
                }
                .buttonStyle(.editorGhost)
                .disabled(!shortcuts.hasChanges)
            }
            .padding(.top, 8)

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
                                if let command = entry.command {
                                    keyButton(command, label: entry.label(shortcuts))
                                } else {
                                    SettingsKeyCap(key: entry.keys)
                                }
                            }
                            .frame(minHeight: 34)
                            if let command = entry.command, recording == command, let error {
                                Text(error)
                                    .font(EditorTypography.helper)
                                    .foregroundStyle(EditorTheme.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.bottom, 6)
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }
    private func keyButton(_ command: EditorShortcutAction, label: String) -> some View {
        let listening = recording == command
        let prompt = command.standard == .unassigned && shortcuts[command] != .unassigned
            ? appLocalized("按新快捷键，⌫ 清除") : appLocalized("按下新快捷键…")
        return Button {
            error = nil
            recording = listening ? nil : command
        } label: {
            SwiftUI.Group {
                if listening {
                    Text(prompt)
                        .font(.appUI(size: 12, weight: .medium))
                        .foregroundStyle(EditorTheme.focus)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(EditorTheme.selectionWash, in: RoundedRectangle(cornerRadius: 6))
                } else {
                    SettingsKeyCap(key: label)
                        .overlay(RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(EditorTheme.focus.opacity(shortcuts[command] == command.standard ? 0 : 0.6)))
                }
            }
            .frame(minWidth: 32, minHeight: 28, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .accessibilityLabel(appLocalized(command.title))
        .accessibilityValue(listening ? prompt : label)
        .accessibilityIdentifier("editor.shortcuts." + command.rawValue)
        .background {
            if listening {
                EditorShortcutCapture { chord in
                    guard recording == command else { return }
                    if let chord, let message = shortcuts.assign(chord, to: command) {
                        error = message
                    } else {
                        recording = nil
                        error = nil
                    }
                }
            }
        }
    }
}

/// Accept key equivalents before the responder chain activates a menu.
/// Removing the view or clicking outside releases the capture immediately.
private struct EditorShortcutCapture: NSViewRepresentable {
    let receive: (EditorKeyChord?) -> Void

    func makeNSView(context: Context) -> EditorShortcutCaptureView {
        let view = EditorShortcutCaptureView()
        view.receive = receive
        return view
    }

    func updateNSView(_ view: EditorShortcutCaptureView, context: Context) {
        view.receive = receive
    }

    static func dismantleNSView(_ view: EditorShortcutCaptureView, coordinator: ()) {
        view.receive = nil
        if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
}

final class EditorShortcutCaptureView: NSView {
    var receive: ((EditorKeyChord?) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.receive != nil else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.firstResponder !== self else { return }
            self.receive?(nil)
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, receive != nil else { return false }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        receive?(event.keyCode == 53 ? nil : EditorKeyChord(event))
    }

    override func cancelOperation(_ sender: Any?) { receive?(nil) }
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
