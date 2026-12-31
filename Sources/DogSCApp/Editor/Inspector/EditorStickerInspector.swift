import RecorderCore
import SwiftUI

struct EditorStickerInspector: View {
    let store: EditorStore
    let id: UUID
    let design: StickerDesign
    let symbol: StickerSymbol
    let onError: (String) -> Void
    @State private var draftInk: HexColor?

    var body: some View {
        EditorInspectorSection("标注", icon: .shape, detail: appLocalized(symbol.info.name)) {
            StickerInspectorSample(design: recolored(draftInk ?? design.ink))
            if let text = design.text {
                EditorCommittingTextField(
                    title: appLocalized(symbol.info.collection == .number ? "步骤编号" : "气泡文字"),
                    text: text
                ) { value in update { $0.text = value } }
                .accessibilityIdentifier("editor.sticker.text")
            }
            EditorHexColorInput(
                title: "标注颜色", value: design.ink,
                onEditingChanged: { changing in
                    guard !changing, let color = draftInk else { return }
                    draftInk = nil
                    if color != design.ink { update { $0.ink = color } }
                }, onPreview: { draftInk = $0 })
            if symbol.canStretch {
                EditorSegmentedControl(options: [0.6, 1, 1.6, 2.4], title: {
                    switch $0 {
                    case 0.6: "窄"
                    case 1: "原比例"
                    case 1.6: "宽"
                    default: "加宽"
                    }
                }, selection: Binding(get: { design.stretch }, set: { value in update { $0.stretch = value } }))
                .accessibilityIdentifier("editor.sticker.stretch")
            }
            if symbol.canMirror {
                Button { update { $0.mirrored.toggle() } } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .mirror, size: 14)
                        Text(appLocalized("水平翻转")).font(EditorTypography.controlLabel)
                        Spacer(minLength: 2)
                        if design.mirrored { AppLineIcon(kind: .check, size: 12) }
                    }
                    .padding(.horizontal, 9).frame(height: 30)
                    .foregroundStyle(design.mirrored ? EditorTheme.focus : EditorTheme.bodyText)
                    .background(design.mirrored ? EditorTheme.selectionWash : EditorTheme.controlWell,
                                in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityAddTraits(design.mirrored ? .isSelected : [])
                .accessibilityIdentifier("editor.sticker.flip")
            }
        }
    }

    private func recolored(_ color: HexColor) -> StickerDesign {
        var copy = design
        copy.ink = color
        return copy
    }

    private func update(_ change: (inout StickerDesign) -> Void) {
        guard store.project.timeline.stickerClips.contains(where: { $0.id == id && $0.design == design }) else { return }
        do { try store.editStickerDesign(id: id, change: change) }
        catch { onError(appErrorDescription(error)) }
    }
}

/// The sample keeps its space during color edits. Only the committed color
/// needs a full-size transparent PNG in the project.
private struct StickerInspectorSample: View {
    let design: StickerDesign
    @State private var image: CGImage?

    var body: some View {
        let rgb = design.ink.components
        let light = 0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue > 0.68
        ZStack {
            if let image {
                Image(decorative: image, scale: 2).resizable().scaledToFit()
            }
        }
        .padding(7).frame(maxWidth: .infinity).frame(height: 62)
        .background(Color(white: light ? 0.20 : 0.94), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: design, initial: true) { _, next in
            image = try? StickerDrawing.render(next, pixels: 320)
        }
        .accessibilityHidden(true)
    }
}
