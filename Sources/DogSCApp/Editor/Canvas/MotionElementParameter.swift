import RecorderCore
import SwiftUI

/// The HTML preview and the saved override use the same precision.
enum MotionElementParameter: Equatable, Sendable {
    case scale, rotation, opacity, radius, strokeWidth

    var title: String {
        switch self {
        case .scale: "大小"
        case .rotation: "旋转"
        case .opacity: "不透明度"
        case .radius: "圆角"
        case .strokeWidth: "描边"
        }
    }

    var action: String {
        switch self {
        case .scale: "调整动效元素大小"
        case .rotation: "旋转动效元素"
        case .opacity: "调整动效元素不透明度"
        case .radius: "调整动效元素圆角"
        case .strokeWidth: "调整动效元素描边"
        }
    }

    var resetValue: Double {
        switch self {
        case .scale, .opacity: 1
        case .rotation, .radius, .strokeWidth: 0
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .scale: 0.25...3
        case .rotation: -180...180
        case .opacity: 0...1
        case .radius: 0...200
        case .strokeWidth: 0...24
        }
    }

    var format: EditorSliderValueFormat {
        switch self {
        case .scale, .opacity: .percent
        case .rotation: .degrees
        case .radius, .strokeWidth: .points
        }
    }

    func resolved(_ value: Double) -> Double {
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        return format == .percent ? (bounded * 100).rounded() / 100 : bounded.rounded()
    }

    func apply(_ value: Double, to edit: inout MotionElementEdit) {
        let next = resolved(value)
        switch self {
        case .scale: edit.scale = next
        case .rotation: edit.rotation = next
        case .opacity: edit.opacity = next
        case .radius: edit.radius = next == 0 ? nil : next
        case .strokeWidth: edit.strokeWidth = next == 0 ? nil : next
        }
    }
}

/// Move only the paused WebKit preview during a drag. Rebuilding the element
/// tree or publishing a document on every mouse event interrupts the gesture.
struct MotionElementSlider: View {
    let editorStore: EditorStore
    let target: MotionElementTarget
    let ids: Set<String>
    let parameter: MotionElementParameter
    let value: Double

    @State private var editing = false
    @State private var draft: Double?
    private var format: EditorSliderValueFormat { parameter.format }

    var body: some View {
        EditorSliderRowLayout {
            Text(appLocalized(parameter.title))
                .font(EditorTypography.controlLabel)
                .foregroundStyle(EditorTheme.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            EditorInspectorParameterReadout(
                title: parameter.title, valueText: format.text(for: draft ?? value), isEditing: editing,
                editConfiguration: .init(
                    draftText: format.editingText(for: value),
                    onBegin: begin, onPreview: previewText,
                    onCommit: { finish(commit: true) }, onCancel: { finish(commit: false) }
                ), showsTitle: false
            )
            .frame(width: EditorPropertyRowMetrics.valueWidth, height: EditorPropertyRowMetrics.headHeight, alignment: .trailing)
            EditorSlider(
                value: Binding(get: { draft ?? value }, set: preview),
                range: parameter.range,
                resetValue: parameter.resetValue,
                formatValue: { format.text(for: $0) },
                showsFloatingValue: false,
                onEditingChanged: { active in
                    if active { begin() } else { finish(commit: true) }
                }
            )
            .accessibilityLabel(appLocalized(parameter.title))
        }
        .onDisappear { finish(commit: false) }
    }

    private func begin() {
        draft = nil
        editing = true
    }

    private func previewText(_ text: String) -> Bool {
        guard let next = format.value(from: text), parameter.range.contains(next) else { return false }
        preview(next)
        return true
    }

    private func preview(_ input: Double) {
        let next = parameter.resolved(input)
        guard editing, draft != next else { return }
        draft = next
        MotionElementEditor.shared.preview(target: target, ids: ids, change: .adjust(parameter, next))
    }

    private func finish(commit: Bool) {
        guard editing else { return }
        editing = false
        defer { draft = nil }
        guard let draft else { return }
        let editor = MotionElementEditor.shared
        let changed = commit && (ids.count > 1 || draft != value)
        guard let preview = editor.takePreview(target: target, ids: ids, change: .adjust(parameter, draft), commit: changed) else { return }
        editorStore.changeMotionElementEdits(target, actionName: parameter.action) {
            $0 = preview.applying(to: $0)
        }
    }
}
