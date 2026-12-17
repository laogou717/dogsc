import AppKit
import RecorderCore
import SwiftUI

struct EditorScenePresetSheet: View {
    @Binding var name: String
    let project: RecorderProject
    let sourceSize: CGSize
    let isUpdating: Bool
    let isSaving: Bool
    let error: String?
    let nameConflict: Bool
    let onCancel: () -> Void
    let onSave: () -> Void
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(appLocalized(isUpdating ? "更新场景预设" : "保存场景预设"))
                    .font(.appUI(size: 15, weight: .semibold))
                Text("把这套配置留给下一次录制。")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("预设名称").font(.appUI(size: 12, weight: .medium))
                TextField("例如：全屏上下裁切", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .disabled(isSaving)
                if nameConflict {
                    Text("这个名称已存在，请换一个名称；更新已有预设请使用“更新此预设”。")
                        .font(.appUI(size: 11))
                        .foregroundStyle(EditorTheme.destructiveText)
                }
            }
            VStack(alignment: .leading, spacing: 13) {
                configurationRow("rectangle.inset.filled", "画布与屏幕", "比例、大小、位置、裁切、样机、描边与阴影")
                HStack {
                    Text("裁切").foregroundStyle(.secondary)
                    Spacer()
                    Text(sceneCropSummary(project.canvas.crop, size: sourceSize))
                        .monospacedDigit()
                }
                .font(.appUI(size: 11))
                configurationRow("person.crop.rectangle", "摄像头", "显隐、布局、形状、外观与蒙版取景")
                configurationRow("cursorarrow.motionlines", "光标与运镜", "光标效果、开场与新动画默认值")
                configurationRow("speaker.wave.2", "声音与背景", "全片音量、静音和背景资源副本")
            }
            .padding(16)
            .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.tile, style: .continuous))
            Text("保留当前项目的素材、剪辑、分段声音和时间线动画。新录制默认场景可在预设菜单中单独选择。")
                .font(.appUI(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.appUI(size: 11)).foregroundStyle(EditorTheme.destructiveText)
            }
            HStack(spacing: 10) {
                if isSaving {
                    ProgressView().controlSize(.small)
                    Text("正在保存背景与配置…").font(.appUI(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.editorQuiet)
                    .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
                    .disabled(isSaving)
                Button(appLocalized(isUpdating ? "更新预设" : "保存预设"), action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.editorPrimary(minHeight: EditorInterfaceHeight.compact))
                    .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous), color: EditorTheme.onAccent.opacity(0.65))
                    .disabled(isSaving || nameConflict || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(EditorTheme.panelSurface)
        .appControlFocusAppearance()
        .interactiveDismissDisabled(isSaving)
        .onAppear { nameFocused = true }
    }

    private func configurationRow(_ icon: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            EditorSymbol(icon, size: 14).frame(width: 18).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.appUI(size: 12, weight: .medium))
                Text(detail).font(.appUI(size: 11)).foregroundStyle(.secondary)
            }
        }
    }
}

private func sceneCropSummary(_ value: NormalizedCrop, size: CGSize) -> String {
    let crop = value.clamped()
    if crop == .full { return appLocalized("完整画面") }
    return "\(appLocalized("上")) \(Int((crop.top * size.height).rounded())) · "
        + "\(appLocalized("下")) \(Int((crop.bottom * size.height).rounded())) · "
        + "\(appLocalized("左")) \(Int((crop.left * size.width).rounded())) · "
        + "\(appLocalized("右")) \(Int((crop.right * size.width).rounded())) px"
}
