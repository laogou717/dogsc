import RecorderCore
import SwiftUI

extension EditorInspectorView {
    func inkInspector(_ clip: StickerClip, design: StickerDesign, kind: StickerInk.Kind, pen: StickerInk) -> some View {
        let id = clip.id
        let defaults = StickerInk(kind, style: pen.style)
        return EditorInspectorSection("标注", icon: .shape, detail: appLocalized(kind.name)) {
            InkInspectorSample(design: design, width: clip.width, rotation: clip.rotationDegrees)
            EditorSegmentedControl(options: StickerInk.Style.allCases, title: \.name,
                selection: Binding(get: { pen.style }, set: { next in
                    editInk(id) { $0.changeInkStyle(to: next) }
                }))
                .accessibilityLabel(appLocalized("贴图风格"))
                .accessibilityIdentifier("editor.ink.style")
            if let text = design.text {
                EditorCommittingTextField(title: appLocalized(kind == .steps ? "步骤编号" : "气泡文字"), text: text) { value in
                    editInk(id) { $0.text = value }
                }
                .accessibilityIdentifier("editor.sticker.text")
            }
            EditorTransactionalColorInput(
                editorStore: editorStore, title: "标注颜色",
                value: editorTimelineBinding(store: editorStore, selection: .sticker(id),
                    get: { $0.stickerClips.first { $0.id == id }?.design?.ink ?? design.ink },
                    set: { timeline, color in
                        guard let i = timeline.stickerClips.firstIndex(where: { $0.id == id }) else { return }
                        timeline.stickerClips[i].design?.ink = color
                    }, actionName: "调整标注", onError: onError),
                commandScope: .selection, selection: .sticker(id), actionName: "调整标注", onError: onError)
            if kind.hasEndpoints || kind == .focus || kind == .encircle {
                overlaySlider("线宽", value: penBinding(id, pen, \.stroke), resetValue: defaults.stroke,
                              range: 1...64, format: .points)
            }
            if kind.isArrow {
                overlaySlider("箭头大小", value: penBinding(id, pen, \.head), resetValue: defaults.head,
                              range: 4...180, format: .points)
                overlaySlider("弧度", value: penBinding(id, pen, \.bend), resetValue: defaults.bend,
                              range: -1...1, format: .percent)
            }
            if kind == .focus || (kind == .marker && pen.style == .gloss) {
                overlaySlider("圆角", value: penBinding(id, pen, \.radius), resetValue: defaults.radius,
                              range: 0...300, format: .points)
            }
            if design.supportsMirror {
                EditorToggle(isOn: Binding(get: { design.mirrored }, set: { mirror in
                    editInk(id) { $0.mirrored = mirror }
                }), title: "水平翻转")
            }
            if let hint = kind.editHint {
                Text(appLocalized(hint)).font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder func inkSizeRows(_ clip: StickerClip, kind: StickerInk.Kind, pen: StickerInk) -> some View {
        let title = kind.hasEndpoints ? "长度" : kind.hasBox ? "宽度" : "大小"
        overlaySlider(title, value: stickerBinding(id: clip.id, keyPath: \.width, fallback: clip.width),
                      resetValue: kind.defaultWidth, range: 0.02...1.5, format: .percent)
        if kind.hasBox {
            // The stored height uses the same units as the width. Show the
            // user a percentage of the actual canvas height, even in portrait.
            let project = editorStore.previewProject
            let aspect = EditorWorkspaceGeometry.aspectRatio(canvas: project.canvas,
                                                             sourceSize: mediaSession.canvasSourceSize(for: project))
            let height = penBinding(clip.id, pen, \.height)
            overlaySlider("高度", value: Binding(get: { height.wrappedValue * aspect },
                set: { height.wrappedValue = min(2, max(0.005, $0 / aspect)) }),
                resetValue: StickerInk(kind, style: pen.style).height * aspect,
                range: (0.005 * aspect)...min(2 * aspect, max(1.5, pen.height * aspect)), format: .percent)
        }
    }

    @ViewBuilder func inkTimingRows(_ clip: StickerClip, kind: StickerInk.Kind, pen: StickerInk) -> some View {
        let id = clip.id
        let rate = max(clip.playbackRate, 0.001)
        let start = clip.sourceStart / rate
        let available = start + clip.timing.duration
        let maxDelay = min(5 / rate, max(0, available - 0.05))
        overlaySlider("入场延迟", value: penBinding(id, pen, \.delay, divisor: rate), resetValue: 0,
                      range: 0...max(0.01, maxDelay, pen.delay / rate), format: .seconds)
        let maxDuration = min(5 / rate, max(0, available - pen.delay / rate))
        overlaySlider("入场时长", value: penBinding(id, pen, \.duration, divisor: rate),
                      resetValue: min(kind.defaultDuration / rate, maxDuration),
                      range: 0...max(0.01, maxDuration, pen.duration / rate), format: .seconds)
            .help(appLocalized("设为 0 秒可直接显示完整贴图"))
        if (pen.delay + pen.duration) / rate > available + 0.0001 {
            let message = pen.delay / rate >= available ? "贴图将在片段结束后才出现，请缩短延迟。" : "时长超过剩余片段，入场将被截断。"
            Text(appLocalized(message)).font(.appUI(size: 12)).foregroundStyle(EditorTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if clip.sourceStart > 0 {
            Button(appLocalized("从片头重新播放入场动画")) {
                setStickerAnimation(id: id) { $0.sourceStart = 0 }
            }
            .buttonStyle(.editorToolbarPress)
            .foregroundStyle(EditorTheme.focus)
        }
        let exit = StickerExitStyle(clip.exitAnimation ?? StickerAnimationPreset.none)
        stickerPropertyRow("退场") {
            EditorSegmentedControl(options: [StickerExitStyle.none, .fade, .shrink], title: \.title,
                selection: Binding(get: { exit }, set: { next in
                    setStickerAnimation(id: id) { $0.exitAnimation = next.preset }
                }))
                .accessibilityLabel(appLocalized("贴图退场方式"))
        }
        if exit != .none {
            overlaySlider("出场时长", value: stickerBinding(id: id, keyPath: \.exitDuration, fallback: clip.exitDuration),
                          resetValue: min(0.16, clip.timing.duration / 4), range: 0...2, format: .seconds)
        }
    }

    private func editInk(_ id: UUID, change: (inout StickerDesign) -> Void) {
        do { try editorStore.editStickerDesign(id: id, change: change) }
        catch { onError(appErrorDescription(error)) }
    }

    private func penBinding(_ id: UUID, _ pen: StickerInk, _ key: WritableKeyPath<StickerInk, Double>,
                            divisor: Double = 1) -> Binding<Double> {
        editorTimelineBinding(store: editorStore, selection: .sticker(id), get: { timeline in
            (timeline.stickerClips.first { $0.id == id }?.design?.motion?[keyPath: key] ?? pen[keyPath: key]) / divisor
        }, set: { timeline, value in
            guard let i = timeline.stickerClips.firstIndex(where: { $0.id == id }) else { return }
            timeline.stickerClips[i].design?.motion?[keyPath: key] = value * divisor
        }, actionName: "调整标注", onError: onError)
    }
}

private extension StickerInk.Kind {
    var editHint: String? {
        switch self {
        case .arrow, .loopArrow: "拖动两端调整起点和终点，拖动菱形调整弧度。"
        case .focus, .encircle, .marker: "拖动边线控制点可单独调整宽度或高度。"
        case .pointer: "空心点是指针起点，实心点是点击位置。"
        case .underline: "从空心点起笔，向实心点划线。"
        case .steps: "用空格分隔，最多 3 个编号，每个编号最多 3 位。"
        case .bubble: nil
        }
    }
}

private struct InkInspectorSample: View {
    let design: StickerDesign
    let width: Double
    let rotation: Double
    @State private var hovering = false

    var body: some View {
        let rgb = design.ink.components
        let light = 0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue > 0.68
        InkArtworkPreview(design: design, width: width, hovering: hovering, rotation: rotation)
            .padding(4).frame(maxWidth: .infinity).frame(height: 84)
            .background(Color(white: light ? 0.20 : 0.94), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle()).onHover { hovering = $0 }
    }
}
