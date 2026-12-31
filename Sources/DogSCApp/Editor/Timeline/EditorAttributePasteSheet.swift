import RecorderCore
import SwiftUI

enum ClipAttributeGroup: Hashable {
    case primary(PrimaryClipAttribute)
    case framing, transition, lens, focus, vignette, texture
    case placement, rotation, opacity, mask, content, cameraMode, mosaic, border, backdrop
    case volume, mix, fades, ducking
    case font, colors, baseline, secondary

    var title: String {
        switch self {
        case let .primary(attribute): attribute.title
        case .framing: appLocalized("构图与定位")
        case .transition: appLocalized("过渡与动效")
        case .lens: appLocalized("镜头效果与纹理")
        case .focus: appLocalized("景深")
        case .vignette: appLocalized("暗角")
        case .texture: appLocalized("纹理")
        case .placement: appLocalized("位置与大小")
        case .rotation: PrimaryClipAttribute.rotation.title
        case .opacity: appLocalized("不透明度")
        case .mask: appLocalized("形状与圆角")
        case .content: appLocalized("画面取景")
        case .cameraMode: appLocalized("摄像头模式")
        case .mosaic: appLocalized("遮罩样式与强度")
        case .border: appLocalized("圆角、描边与阴影")
        case .backdrop: appLocalized("背景虚化与图层可见性")
        case .volume: appLocalized("音量")
        case .mix: PrimaryClipAttribute.mix.title
        case .fades: appLocalized("淡入与淡出")
        case .ducking: appLocalized("人声避让")
        case .font: appLocalized("字体与字号")
        case .colors: appLocalized("文字颜色与背景")
        case .baseline: appLocalized("底部边距")
        case .secondary: appLocalized("显示副字幕")
        }
    }
}

struct AttributePasteRequest: Identifiable {
    let id = UUID()
    let session: EditorSessionID
    let revision: UInt64
    let clipboardChange: Int
    let targets: Set<EditorSelection>
    let groups: [ClipAttributeGroup]
}

struct EditorAttributePasteSheet: View {
    let request: AttributePasteRequest
    let onCancel: () -> Void
    let onPaste: (Set<ClipAttributeGroup>) -> Void
    @State private var excluded: Set<ClipAttributeGroup> = []

    var body: some View {
        let selected = Set(request.groups).subtracting(excluded)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("粘贴属性").font(.appUI(size: 16, weight: .semibold))
                    Text(String(format: appLocalized("应用到 %lld 个片段"), Int64(request.targets.count)))
                        .font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                }
                Spacer()
                Button(excluded.isEmpty ? appLocalized("取消全选") : appLocalized("全选")) {
                    excluded = excluded.isEmpty ? Set(request.groups) : []
                }
                .font(.appUI(size: 12)).buttonStyle(.plain).foregroundStyle(EditorTheme.accent)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(request.groups, id: \.self) { group in
                    Toggle(isOn: Binding(get: { !excluded.contains(group) }, set: { enabled in
                        if enabled { excluded.remove(group) } else { excluded.insert(group) }
                    })) {
                        Text(group.title).frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox).tint(EditorTheme.accent)
                    .font(.appUI(size: 13)).frame(height: 31)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 9))
            HStack(spacing: 10) {
                Spacer()
                Button("取消", action: onCancel).buttonStyle(.editorGhost).keyboardShortcut(.cancelAction)
                Button("粘贴") { onPaste(selected) }
                    .buttonStyle(.editorPrimary(minHeight: 30)).keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty)
            }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .padding(20).frame(width: 344).background(EditorTheme.panelRaised)
    }
}
