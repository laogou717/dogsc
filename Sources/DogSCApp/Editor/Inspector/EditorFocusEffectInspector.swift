import AppKit
import RecorderCore
import SwiftUI

/// Shared by zoom and screen 3D clips. All changes use the same selection
/// transaction as the other animation parameters (one drag / one undo).
struct EditorFocusEffectInspector: View {
    @ObservedObject var editorStore: EditorStore
    let selection: EditorSelection
    let onError: (String) -> Void

    private var effect: FocusEffect? {
        switch selection {
        case let .zoom(id):
            return editorStore.previewProject.zoomAnimations.first { $0.id == id }?.focusEffect
        case let .screenMotion(id):
            return editorStore.previewProject.timeline.screenMotionClips.first { $0.id == id }?.focusEffect
        default: return nil
        }
    }

    private var isScreenMotion: Bool {
        if case .screenMotion = selection { return true }
        return false
    }

    var body: some View {
        EditorInspectorSection("景深模糊") {
            EditorToggle(isOn: Binding(get: { effect != nil }, set: {
                update($0 ? FocusEffect(linear: isScreenMotion) : nil)
                commit()
            }), title: "启用")
            .accessibilityLabel(appLocalized("启用景深模糊"))

            if let effect {
                let shape = effect.resolvedShape
                EditorSegmentedControl(
                    options: [FocusEffectShape.linear, .radial],
                    title: { $0 == .linear ? "景深带" : "圆形焦点" },
                    selection: Binding(get: { shape }, set: { next in
                        var updated = effect
                        updated.shape = next
                        if next == .linear {
                            updated.dimming = 0
                            if isScreenMotion && updated.autoAlignTilt == nil {
                                updated.autoAlignTilt = true
                            }
                        }
                        update(updated)
                        commit()
                    })
                )

                EditorSegmentedControl(
                    options: FocusEffectTarget.allCases,
                    title: { target in
                        switch target {
                        case .animation: return "随运镜"
                        case .pointer: return "随鼠标"
                        case .fixed: return "自定义"
                        }
                    },
                    selection: Binding(get: { effect.target }, set: { target in
                        var updated = effect
                        updated.target = target
                        update(updated)
                        commit()
                    })
                )

                if shape == .linear {
                    if isScreenMotion {
                        EditorToggle(isOn: Binding(get: { effect.alignsWithScreenTilt }, set: { aligned in
                            var updated = effect
                            updated.autoAlignTilt = aligned
                            update(updated)
                            commit()
                        }), title: "随 3D 倾斜自动对齐")
                        .help(appLocalized("根据当前 3D 倾斜方向自动计算景深焦平面角度"))
                    }
                    if !isScreenMotion || !effect.alignsWithScreenTilt {
                        MotionValueSlider(title: "方向", value: effect.angleDegrees ?? 0, range: 0...360,
                            valueText: EditorSliderValueFormat.degrees.text(for: effect.angleDegrees ?? 0),
                            formatValue: { EditorSliderValueFormat.degrees.text(for: $0) }, inputFormat: .degrees,
                            onChanged: { value in
                                var updated = effect
                                updated.autoAlignTilt = false
                                updated.angleDegrees = value
                                update(updated)
                            }, onEditingEnded: commit, onEditingCancelled: { editorStore.cancelInteraction() },
                            onTextPreviewValidityChanged: updateTextDraftValidity)
                    }
                }

                if effect.target == .fixed {
                    EditorPositionPad(title: "对焦位置", point: effect.center,
                        onChanged: { point in
                            var updated = effect
                            updated.center = point
                            update(updated)
                        }, onEnded: commit, onCancelled: { editorStore.cancelInteraction() },
                        onTextPreviewValidityChanged: updateTextDraftValidity)
                }

                parameter("清晰范围", keyPath: \.size, range: 0.1...1, effect: effect)
                parameter("模糊程度", keyPath: \.blur, range: 0...1, effect: effect)
                parameter("过渡柔和", keyPath: \.softness, range: 0...1, effect: effect)
                if shape == .radial {
                    parameter("暗角", keyPath: \.dimming, range: 0...1, effect: effect)
                }
            }
        }
    }

    private func parameter(_ title: String, keyPath: WritableKeyPath<FocusEffect, Double>,
                           range: ClosedRange<Double>, effect: FocusEffect) -> some View {
        MotionValueSlider(title: title, value: effect[keyPath: keyPath], range: range,
            valueText: EditorSliderValueFormat.percent.text(for: effect[keyPath: keyPath]),
            formatValue: { EditorSliderValueFormat.percent.text(for: $0) }, inputFormat: .percent,
            onChanged: { value in
                var updated = effect
                updated[keyPath: keyPath] = value
                update(updated)
            }, onEditingEnded: commit, onEditingCancelled: { editorStore.cancelInteraction() },
            onTextPreviewValidityChanged: updateTextDraftValidity)
    }

    private func update(_ proposed: FocusEffect?) {
        guard editorStore.selection == selection else { return }
        _ = editorStore.beginContinuousInteraction(commandScope: .selection)
        editorStore.updateInteraction { project in
            switch selection {
            case let .zoom(id):
                guard let index = project.zoomAnimations.firstIndex(where: { $0.id == id }) else { return }
                project.zoomAnimations[index].focusEffect = proposed
            case let .screenMotion(id):
                guard let index = project.timeline.screenMotionClips.firstIndex(where: { $0.id == id }) else { return }
                project.timeline.screenMotionClips[index].focusEffect = proposed
            default: break
            }
        }
    }

    private func updateTextDraftValidity(_ isValid: Bool) {
        guard editorStore.selection == selection else { return }
        updateEditorTextPreviewValidity(
            store: editorStore, isValid: isValid,
            commandScope: .selection, selection: selection,
            actionName: "调整景深模糊"
        )
    }

    private func commit() {
        updateEditorContinuousInteraction(store: editorStore, isEditing: false,
            commandScope: .selection, actionName: "调整景深模糊", onError: onError)
    }
}
