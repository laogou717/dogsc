import RecorderCore
import SwiftUI

/// Local text state plus the stable color captured when an edit begins.
struct HexColorDraft: Equatable {
    private(set) var committed: HexColor
    private(set) var text: String

    init(committed: HexColor) {
        self.committed = committed
        text = committed.hexString
    }

    var parsed: HexColor? {
        HexColor(text)
    }

    var isValid: Bool {
        parsed != nil
    }

    var isDirty: Bool {
        text != committed.hexString
    }

    mutating func updateText(_ value: String) {
        text = value
    }

    mutating func cancel() {
        text = committed.hexString
    }

    /// Synchronizes an external undo, preset or project switch while this
    /// field is not actively editing.
    mutating func rebase(_ value: HexColor) {
        committed = value
        text = value.hexString
    }
}

/// Shared background/border color editor. Valid picker and text changes are
/// published immediately for visual feedback; the owner decides how the whole
/// editing session is committed as one undoable command.
struct EditorHexColorInput: View {
    let title: String
    let value: HexColor
    let mixedValues: Bool
    let onCancelMixedEdit: (() -> Void)?
    let onEditingChanged: (Bool) -> Void
    let onPreview: (HexColor) -> Void

    @State private var draft: HexColorDraft
    @State private var pickerDraft: HexColor
    @State private var showsPicker = false
    @State private var interactionIsActive = false
    @FocusState private var textIsFocused: Bool
    @State private var startedMixed = false
    @State private var editedText = false
    private var placeholder: Bool { mixedValues && !editedText }

    init(
        title: String,
        value: HexColor,
        mixedValues: Bool = false,
        onCancelMixedEdit: (() -> Void)? = nil,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
        onPreview: @escaping (HexColor) -> Void
    ) {
        self.title = title
        self.value = value
        self.mixedValues = mixedValues
        self.onCancelMixedEdit = onCancelMixedEdit
        self.onEditingChanged = onEditingChanged
        self.onPreview = onPreview
        _draft = State(initialValue: HexColorDraft(committed: value))
        _pickerDraft = State(initialValue: value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Same row grammar as every parameter: name on the left, the
            // value (a swatch and its hex) on the right.
            HStack(spacing: EditorPropertyRowMetrics.gap) {
                Text(appLocalized(title))
                    .font(.appUI(size: 13))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1)
                    .frame(width: EditorPropertyRowMetrics.labelWidth, alignment: .leading)
                    .accessibilityHidden(true)
                HStack(spacing: 7) {
                    Button(action: presentColorPicker) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(placeholder ? EditorTheme.chrome(0.1) : Color(hex: draft.parsed ?? draft.committed))
                            .overlay {
                                if placeholder { Text("—").font(.appUI(size: 10)).foregroundStyle(EditorTheme.secondaryText) }
                            }
                            .frame(width: 16, height: 16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(.black.opacity(0.14), lineWidth: 1)
                            )
                            .frame(width: 22, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.editorSwatch)
                    .accessibilityLabel(String(format: appLocalized("选择%@"), appLocalized(title)))
                    .help(String(format: appLocalized("打开%@取色器"), appLocalized(title)))
                    .editorPopoverKeyboardEntry(action: presentColorPicker)
                    .editorPopover(isPresented: $showsPicker, arrowEdge: .trailing, establishesKeyboardEntry: false) {
                        pickerPopover
                    }

                    TextField(
                        placeholder ? "—" : "#RRGGBB",
                        text: Binding(
                            get: { placeholder ? "" : draft.text },
                            set: { updateTextDraft($0) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .tint(nil)
                    .font(.appUI(size: 13).monospacedDigit())
                    .focused($textIsFocused)
                    .onSubmit(submitTextDraft)
                    .onExitCommand {
                        pickerDraft = draft.committed
                        draft.cancel()
                        if startedMixed {
                            editedText = false
                            onCancelMixedEdit?()
                        } else {
                            onPreview(draft.committed)
                        }
                        textIsFocused = false
                    }
                    .onChange(of: textIsFocused) { _, isFocused in
                        if isFocused {
                            startedMixed = mixedValues
                            beginColorInteraction()
                        } else {
                            if !startedMixed || editedText { finishTextEditing() }
                            startedMixed = false
                            editedText = false
                            endColorInteraction()
                        }
                    }
                    .accessibilityLabel(String(format: appLocalized("%@十六进制值"), appLocalized(title)))
                }
                .padding(.leading, 5)
                .padding(.trailing, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: EditorPropertyRowMetrics.height)
                .background(
                    EditorTheme.chrome(textIsFocused ? 0.08 : 0.045),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            if draft.isDirty, !draft.isValid {
                Text("请输入 6 位十六进制颜色，例如 #D8B26A")
                    .font(EditorTypography.helper)
                    .foregroundStyle(EditorTheme.destructiveText)
                    .accessibilityLabel(String(format: appLocalized("%@格式无效"), appLocalized(title)))
            }
        }
        .onChange(of: value) { _, newValue in
            // Our own preview keeps the original text-edit baseline for Esc.
            // Undo or another external edit must replace even a focused draft,
            // otherwise blur would publish the old color over that edit.
            guard !interactionIsActive || newValue != pickerDraft else { return }
            draft.rebase(newValue)
            pickerDraft = newValue
            endColorInteraction()
        }
        .onChange(of: showsPicker) { _, isPresented in
            if isPresented {
                beginColorInteraction()
            } else {
                draft.rebase(pickerDraft)
                endColorInteraction()
            }
        }
        .onDisappear {
            endColorInteraction()
        }
    }

    private func presentColorPicker() {
        pickerDraft = draft.parsed ?? draft.committed
        showsPicker = true
    }

    private var pickerPopover: some View {
        EditorColorPalette(title: title, value: pickerDraft, onPreview: previewPickerColor)
    }

    private func submitTextDraft() {
        guard !placeholder, let color = draft.parsed else { return }
        pickerDraft = color
        onPreview(color)
        draft.rebase(color)
        textIsFocused = false
    }

    private func finishTextEditing() {
        guard let color = draft.parsed else {
            draft.updateText(pickerDraft.hexString)
            return
        }
        pickerDraft = color
        onPreview(color)
        draft.rebase(color)
    }

    private func updateTextDraft(_ text: String) {
        editedText = true
        draft.updateText(text)
        guard let color = draft.parsed else { return }
        beginColorInteraction()
        pickerDraft = color
        onPreview(color)
    }

    private func previewPickerColor(_ color: HexColor) {
        beginColorInteraction()
        pickerDraft = color
        draft.updateText(color.hexString)
        onPreview(color)
    }

    private func beginColorInteraction() {
        guard !interactionIsActive else { return }
        interactionIsActive = true
        onEditingChanged(true)
    }

    private func endColorInteraction() {
        guard interactionIsActive else { return }
        interactionIsActive = false
        onEditingChanged(false)
    }
}

/// Gives every editor color well the same direct-preview and single-command
/// lifecycle as the transactional sliders.
struct EditorTransactionalColorInput: View {
    let editorStore: EditorStore
    let title: String
    let value: Binding<HexColor>
    let commandScope: EditorInteractionCommandScope
    var selection: EditorSelection? = nil
    let actionName: String
    let onError: (String) -> Void
    var presentsPalette = false
    var mixedValues = false
    @State private var ownedInteractionID: UUID?

    var body: some View {
        Group {
            if presentsPalette {
                EditorColorPalette(title: title, value: value.wrappedValue) { color in
                    value.wrappedValue = color
                }
                .onAppear { updateInteraction(true) }
                .onDisappear { updateInteraction(false) }
            } else {
                EditorHexColorInput(
                    title: title,
                    value: value.wrappedValue,
                    mixedValues: mixedValues,
                    onCancelMixedEdit: {
                        guard let ownedInteractionID, editorStore.interaction?.id == ownedInteractionID else { return }
                        editorStore.cancelInteraction()
                    },
                    onEditingChanged: updateInteraction
                ) { color in
                    value.wrappedValue = color
                }
            }
        }
    }

    private func updateInteraction(_ isEditing: Bool) {
        if isEditing {
            _ = editorStore.beginContinuousInteraction(
                commandScope: commandScope,
                selection: selection,
                commitsWhenReplacedAs: actionName
            )
            ownedInteractionID = editorStore.interaction?.id
            return
        }
        defer { ownedInteractionID = nil }
        guard let ownedInteractionID,
              editorStore.interaction?.id == ownedInteractionID,
              editorStore.interaction?.commandScope == commandScope
        else { return }
        do {
            _ = try editorStore.commitInteraction(actionName: actionName)
        } catch {
            editorStore.cancelInteraction()
            onError(error.localizedDescription)
        }
    }
}
