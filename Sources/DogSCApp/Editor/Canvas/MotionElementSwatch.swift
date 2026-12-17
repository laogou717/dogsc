import RecorderCore
import SwiftUI

enum MotionElementPaint: Equatable, Sendable {
    case text, fill, stroke

    func hex(in edit: MotionElementEdit) -> String? {
        switch self {
        case .text: edit.color
        case .fill: edit.fill
        case .stroke: edit.strokeColor
        }
    }

    func apply(_ hex: String?, to edit: inout MotionElementEdit) {
        switch self {
        case .text: edit.color = hex
        case .fill: edit.fill = hex
        case .stroke: edit.strokeColor = hex
        }
    }
}

/// Both palettes preview the same page. Only closing the palette writes
/// the chosen colour to the clip. An empty well preserves transparency.
struct MotionElementSwatch: View {
    let editorStore: EditorStore
    let target: MotionElementTarget
    let id: String
    let title: String
    let paint: MotionElementPaint
    let override: String?
    let original: String?
    var compact = false

    @State private var draft: HexColor?
    @State private var presented = false

    private var color: HexColor? {
        draft ?? (override ?? original).flatMap { HexColor($0) }
    }

    var body: some View {
        HStack(spacing: 4) {
            swatch
                .help(appLocalized(title))
                .accessibilityLabel(String(format: appLocalized("选择%@"), appLocalized(title)))
                .accessibilityValue(color?.hexString ?? appLocalized("无填充"))
                .editorPopover(isPresented: presentation, arrowEdge: compact ? .bottom : .trailing,
                               establishesKeyboardEntry: false) {
                    EditorColorPalette(title: appLocalized(title), value: color ?? HexColor(rgb24: 0xFFFFFF),
                                       onPreview: preview)
                }
            if !compact, override != nil {
                EditorFloatBarButton(icon: .undo, help: "还原模板颜色") {
                    apply(.init(target: target, ids: [id], change: .paint(paint, nil)))
                }
            }
        }
        .onDisappear { finish(commit: false) }
    }

    @ViewBuilder private var swatch: some View {
        if compact {
            Button { presented = true } label: {
                EditorFloatBarButtonSurface(isOn: presented) { chip }
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 7, showsHover: false))
        } else {
            Button { presented = true } label: {
                HStack(spacing: 6) {
                    chip
                    Text(color?.hexString ?? appLocalized("无填充"))
                        .font(EditorTypography.controlLabel.monospacedDigit())
                        .foregroundStyle(color == nil ? EditorTheme.secondaryText : EditorTheme.primaryText)
                }
                .padding(.horizontal, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 30)
                .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.editorSwatch)
        }
    }

    @ViewBuilder private var chip: some View {
        if let color {
            let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
            shape.fill(Color(hex: color))
                .overlay(shape.strokeBorder(EditorTheme.hairline))
                .frame(width: 14, height: 14)
        } else {
            AppLineIcon(kind: .plus, size: 14).foregroundStyle(EditorTheme.secondaryText)
        }
    }

    private var presentation: Binding<Bool> {
        Binding(get: { presented }, set: { open in
            if !open { finish(commit: true) }
            presented = open
        })
    }

    private func preview(_ next: HexColor) {
        draft = next
        MotionElementEditor.shared.preview(target: target, ids: [id], change: .paint(paint, next.hexString))
        // The macOS colour sampler may return after the panel has closed.
        if !presented { finish(commit: true) }
    }

    private func finish(commit: Bool) {
        guard let next = draft?.hexString else { return }
        draft = nil
        if let live = MotionElementEditor.shared.takePreview(
            target: target, ids: [id], change: .paint(paint, next), commit: commit && next != (override ?? original)
        ) {
            apply(live)
        }
    }

    private func apply(_ change: MotionElementEditor.LiveDrag) {
        editorStore.changeMotionElementEdits(target, actionName: paint == .stroke ? "修改动效描边颜色" : "修改动效颜色") {
            $0 = change.applying(to: $0)
        }
    }
}
