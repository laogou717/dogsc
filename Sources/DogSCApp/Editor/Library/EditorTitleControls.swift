import RecorderCore
import SwiftUI

/// The typography shown on a tile uses the same face and tracking as the saved image.
private struct TitleSample: View {
    let card: TitleCard
    let size: CGFloat

    var body: some View {
        let ink = card.ink.components
        let lightText = ink.red * 0.213 + ink.green * 0.715 + ink.blue * 0.072 > 0.52
        Text(verbatim: card.text)
            .font(Font(card.face.font(size)))
            .tracking(card.face.tracking * size)
            .foregroundStyle(Color(.sRGB, red: ink.red, green: ink.green, blue: ink.blue))
            .lineLimit(1).minimumScaleFactor(0.4).padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(lightText ? Color.black.opacity(0.87) : EditorTheme.mediaAccent.opacity(0.94),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
    }
}

struct EditorTitleShelf: View {
    let add: (TitleCard) -> Void

    var body: some View {
        LazyVGrid(columns: [.init(.flexible(), spacing: 7), .init(.flexible())], spacing: 7) {
            ForEach(TitleCard.Face.allCases, id: \.self) { face in
                let card = face.sample
                Button { add(card) } label: {
                    TitleSample(card: card, size: 18).frame(height: 54)
                }
                .buttonStyle(.editorToolbarPress)
                .onDrag { EditorMediaDrag.provider(for: .title(card)) }
                .accessibilityLabel(appLocalized("添加标题") + " " + appLocalized(face.name))
                .help(appLocalized("点按添加标题，或拖到时间线"))
            }
        }
    }
}

struct EditorTitleInspector: View {
    let store: EditorStore
    let id: UUID
    let title: TitleCard
    let onError: (String) -> Void
    @State private var editing = false
    @State private var ink: HexColor?

    var body: some View {
        EditorInspectorSection("标题", icon: .text) {
            if editing {
                EditorInlineNameField(id: id, name: title.text, label: "标题") { text in
                    editing = false
                    if let text { update { $0.text = text } }
                }
                .frame(height: 32)
            } else {
                Button { editing = true } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: title.text).font(EditorTypography.controlLabel).lineLimit(1)
                        Spacer(minLength: 2)
                        AppLineIcon(kind: .pencil, size: 14).foregroundStyle(EditorTheme.secondaryText)
                    }
                    .padding(.horizontal, 9).frame(height: 32)
                    .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .help(appLocalized("修改标题"))
                .accessibilityIdentifier("editor.title.text")
            }
            EditorSegmentedControl(
                options: TitleCard.Face.allCases, title: { $0.name },
                selection: Binding(get: { title.face }, set: { face in update { $0.face = face } })
            )
            EditorHexColorInput(
                title: "文字颜色", value: title.ink,
                onEditingChanged: { changing in
                    if !changing, let color = ink {
                        ink = nil
                        if color != title.ink { update { $0.ink = color } }
                    }
                },
                onPreview: { ink = $0 }
            )
            if let ink {
                TitleSample(card: TitleCard(text: title.text, face: title.face, ink: ink), size: 18)
                    .frame(height: 44)
            }
        }
    }

    private func update(_ change: (inout TitleCard) -> Void) {
        do { try store.editTitle(id: id, change: change) }
        catch { onError(appErrorDescription(error)) }
    }
}
