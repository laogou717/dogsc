import AppKit
import RecorderCore
import SwiftUI

struct RecorderSetupSurface: View {
    @ObservedObject var model: AppModel
    @AppStorage(RecorderSourceMode.preferenceKey) private var storedMode = CaptureSource.display.rawValue
    @State private var wheelPosition: Int?
    @State private var wheelHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mode: CaptureSource {
        CaptureSource.recorderChoice(storedMode)
    }

    var body: some View {
        RecorderBarRow(height: 56) {
            wheel
                .firstUseTourTarget("recorder.source", in: .recorder, highlight: .recorderControl)
                .padding(.leading, 8)

            Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 20).padding(.leading, 5)
            HStack(spacing: 0) {
                RecorderPopoverButton(id: "microphone", title: "麦克风", width: 44, height: 44) {
                    stateGlyph(.mic, enabled: model.configuration.recordsMicrophone)
                } panel: { RecorderInputPopover(model: model, kind: .microphone) }
                if mode == .cameraOnly {
                    CameraMirrorButton(model: model, size: 44)
                    RecorderPopoverButton(id: "camera-beauty", title: "美颜", width: 44, height: 44) {
                        AppLineIcon(kind: .sparkle, size: 17)
                            .foregroundStyle(model.recordingCameraBeauty.isEnabled ? EditorTheme.accent : EditorTheme.primaryText)
                    } panel: {
                        RecorderPopoverSurface {
                            CameraBeautyControls(model: model)
                        }
                    }
                } else {
                    RecorderPopoverButton(id: "camera", title: "摄像头", width: 44, height: 44) {
                        stateGlyph(.camera, enabled: model.configuration.recordsCamera)
                    } panel: { RecorderInputPopover(model: model, kind: .camera) }
                    RecorderPopoverButton(id: "system-audio", title: mode == .device ? "设备声音" : "系统声音", width: 44, height: 44) {
                        stateGlyph(.speaker, enabled: model.configuration.recordsSystemAudio)
                    } panel: { RecorderInputPopover(model: model, kind: .systemAudio, source: mode.pickerMode) }
                }
            }
            .animation(RecorderMotion.fade, value: mode == .cameraOnly)
            .firstUseTourTarget("recorder.inputs", in: .recorder, highlight: .recorderControl)

            RecorderPopoverButton(id: "destination", title: "录制设置", width: 44, height: 44, panelWidth: 312) {
                RecorderGlyph(.dots, 15)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .frame(width: 44, height: 44)
            } panel: { RecorderSavePopover(model: model, mode: mode) }
            .firstUseTourTarget("recorder.save", in: .recorder, highlight: .recorderControl)
        } trailing: {
            recordButton.padding(.leading, 8)
            RecorderDragGrip().padding(.trailing, 4)
        }
        .foregroundStyle(EditorTheme.primaryText)
        .onAppear {
            let restored = mode.rawValue
            if storedMode != restored { storedMode = restored }
        }
        .background {
            RecorderEditorShortcut(model: model)
        }
        .firstUseTour(.recorder, enabled: model.phase == .setup && !model.showsRequiredPermissionGate)
    }

    private func stateGlyph(_ mark: RecorderGlyph.Mark, enabled: Bool) -> some View {
        RecorderGlyph(mark, muted: !enabled)
            .foregroundStyle(enabled ? EditorTheme.primaryText : EditorTheme.tertiaryText)
            .id(enabled)
            .transition(.opacity)
            .animation(RecorderMotion.quick, value: enabled)
    }

    // Keep all faces in the wheel so rapid input can reverse direction without
    // stacking outgoing labels. The longest translation sets a stable width.
    private var wheel: some View {
        let modes = CaptureSource.allCases
        let index = modes.firstIndex(of: mode) ?? 0
        let position = wheelPosition.flatMap { ($0 - index).isMultiple(of: modes.count) ? $0 : nil } ?? index
        return HStack(spacing: 0) {
            ZStack {
                ForEach(Array(modes.enumerated()), id: \.offset) { i, item in
                    modeLabel(item).modifier(RecorderWheelFace(
                        position: CGFloat(i - position), count: CGFloat(modes.count)
                    ))
                }
            }
            .frame(minWidth: 52, minHeight: 34, maxHeight: 34)
            .clipped().accessibilityHidden(true)
            .animation(reduceMotion ? nil : RecorderMotion.settle, value: position)
            RecorderGlyph(.arrows, 10)
                .foregroundStyle(wheelHovered ? EditorTheme.primaryText : EditorTheme.secondaryText)
                .scaleEffect(y: wheelHovered && !reduceMotion ? 1.1 : 1)
                .frame(width: RecorderModeWheelInput.arrowColumnWidth)
        }
        .padding(.leading, 10)
        .frame(height: 40)
        .background(wheelHovered ? EditorTheme.selectionWash : .clear,
                    in: RoundedRectangle(cornerRadius: RecorderStyle.controlRadius, style: .continuous))
        .animation(RecorderMotion.quick, value: wheelHovered)
        .overlay {
            RecorderModeWheelInput(label: appLocalized(Self.label(for: mode))) { step in roll(step) }
        }
        .onHover { wheelHovered = $0 }
        .help(RecorderModeWheelInput.helpText)
    }

    private func modeLabel(_ source: CaptureSource) -> some View {
        HStack(spacing: 8) {
            RecorderModeGlyph(mode: source).foregroundStyle(EditorTheme.accent)
            Text(appLocalized(Self.label(for: source))).font(.appUI(size: 13, weight: .semibold))
                .fixedSize()
        }
    }

    private var recordButton: some View {
        let preview = mode == .cameraOnly
        let title = appLocalized(preview ? "打开相机预览" : "开始录制")
        return RecorderNativeActionButton(accessibilityLabel: title,
            accessibilityIdentifier: RecorderCaptureSourceAccessibilityID.value(for: mode), isEnabled: true,
            width: 44, height: 44, cornerRadius: RecorderStyle.controlRadius, highlightOpacity: 0,
            action: { model.confirmRecorderChoice(mode) }) {
                RecorderTakeKey(stopping: false, preview: preview)
                    .frame(width: 44, height: 44)
            }
            .help(title)
    }

    private func roll(_ step: Int) {
        let all = CaptureSource.allCases
        guard step != 0, let index = all.firstIndex(of: mode) else { return }
        let next = all[(index + step % all.count + all.count) % all.count]
        let baseline = wheelPosition.flatMap { ($0 - index).isMultiple(of: all.count) ? $0 : nil } ?? index
        wheelPosition = baseline + step
        RecorderPopoverPresenter.shared.dismiss()
        if model.captureSetup.selectedSource != nil { model.captureSetup.reset() }
        storedMode = next.rawValue
    }

    private static func label(for mode: CaptureSource) -> String {
        switch mode {
        case .display: "屏幕"
        case .window: "窗口"
        case .area: "区域"
        case .device: "设备"
        case .cameraOnly: "相机"
        }
    }
}

private struct RecorderWheelFace: ViewModifier, Animatable {
    var position: CGFloat
    let count: CGFloat
    nonisolated var animatableData: CGFloat {
        get { position }
        set { position = newValue }
    }
    func body(content: Content) -> some View {
        let delta = position.remainder(dividingBy: count)
        content.animation(nil) { $0.offset(y: delta * 30).opacity(max(0, 1 - abs(delta))) }
    }
}

struct RecorderModeGlyph: View {
    let mode: CaptureSource
    var size: CGFloat = 18
    var body: some View {
        switch mode {
        case .display: RecorderGlyph(.display, size)
        case .window: RecorderGlyph(.window, size)
        case .area: RecorderGlyph(.region, size)
        case .device: RecorderGlyph(.phone, size)
        case .cameraOnly: RecorderGlyph(.camera, size)
        }
    }

}

/// The wheel's input surface: scroll to roll either way, click or press the
/// arrow keys to step. One AppKit view so the first click lands even while
/// another app is frontmost.
struct RecorderModeWheelInput: NSViewRepresentable {
    static let arrowColumnWidth: CGFloat = 28
    static var helpText: String { appLocalized("上箭头选上一项，其他位置选下一项，也可滚动切换") }
    @Environment(\.locale) private var locale
    let label: String
    let onStep: (Int) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) {
        _ = locale
        view.onStep = onStep
        view.setAccessibilityLabel(appLocalized("录制模式"))
        view.setAccessibilityHelp(Self.helpText)
        view.setAccessibilityValue(label)
    }

    final class WheelView: NSView {
        var onStep: (Int) -> Void = { _ in }
        private var travel: CGFloat = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setAccessibilityElement(true)
            setAccessibilityRole(.incrementor)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let inArrows = point.x >= bounds.maxX - RecorderModeWheelInput.arrowColumnWidth
            let upperHalf = isFlipped ? point.y < bounds.midY : point.y > bounds.midY
            onStep(inArrows && upperHalf ? -1 : 1)
        }

        override func scrollWheel(with event: NSEvent) {
            // A trackpad reports many small deltas; a mouse wheel reports lines.
            if event.phase == .began { travel = 0 }
            travel += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
            let notch: CGFloat = 26
            // Scrolling has no mouse-down. Only a deliberate step should
            // focus the bar, never trackpad noise or residual momentum.
            if abs(travel) >= notch, event.momentumPhase.isEmpty {
                (window as? RecorderPanel)?.onUserInteraction?()
            }
            while travel >= notch { travel -= notch; onStep(-1) }
            while travel <= -notch { travel += notch; onStep(1) }
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 125, 124: performStep(1)
            case 126, 123: performStep(-1)
            default: super.keyDown(with: event)
            }
        }

        @discardableResult private func performStep(_ direction: Int) -> Bool {
            (window as? RecorderPanel)?.onUserInteraction?()
            onStep(direction)
            return true
        }

        override func accessibilityPerformIncrement() -> Bool { performStep(1) }
        override func accessibilityPerformDecrement() -> Bool { performStep(-1) }
        override func accessibilityPerformPress() -> Bool { performStep(1) }
    }
}

struct RecorderLevelBars: View {
    @ObservedObject var meter: LiveMicrophoneLevelState
    var active = true
    var count = 4
    var height: CGFloat = 14
    private static let response: [Double] = [0.62, 1, 0.8, 0.5, 0.9, 0.7, 0.55, 0.95]

    var body: some View {
        let level = active ? min(max(meter.value, 0), 1) : 0
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                let reach = min(1, level * 1.6 * Self.response[index % Self.response.count])
                Capsule()
                    .fill(level > 0.02 ? EditorTheme.accent : EditorTheme.tertiaryText)
                    .frame(width: 2.5, height: 3 + (height - 3) * reach)
            }
        }
        .frame(height: height)
        .animation(RecorderMotion.reduces ? nil : .spring(response: 0.18, dampingFraction: 0.6), value: level)
        .accessibilityHidden(true)
    }
}
