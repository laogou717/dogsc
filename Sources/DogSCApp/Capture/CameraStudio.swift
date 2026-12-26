import AppKit
import Combine
import RecorderCore
import SwiftUI

struct CameraMirrorButton: View {
    @ObservedObject var model: AppModel
    var size: CGFloat = 32

    var body: some View {
        Button { model.recordingCameraMirrored.toggle() } label: {
            AppLineIcon(kind: .mirror, size: 17)
                .foregroundStyle(model.recordingCameraMirrored ? EditorTheme.focus : EditorTheme.primaryText)
                .frame(width: 32, height: 32)
                .background(model.recordingCameraMirrored ? EditorTheme.selectionWash : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 8))
        .help(appLocalized("镜像画面")).accessibilityLabel(appLocalized("镜像画面"))
        .accessibilityAddTraits(model.recordingCameraMirrored ? .isSelected : [])
        .animation(RecorderMotion.quick, value: model.recordingCameraMirrored)
    }
}

struct CameraBeautyControls: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 4) {
            RecorderSaveToggleRow(
                title: "美颜",
                symbol: "sparkles",
                isOn: Binding(
                    get: { model.recordingCameraBeauty.isEnabled },
                    set: model.setRecordingBeautyEnabled
                )
            )
            if model.recordingCameraBeauty.isEnabled {
                slider("磨皮", $model.recordingCameraBeauty.smoothing, resetValue: CameraStyle().beauty.smoothing)
                slider("美白", $model.recordingCameraBeauty.whitening, resetValue: CameraStyle().beauty.whitening)
            }
        }
    }

    private func slider(_ title: String, _ amount: Binding<Double>, resetValue: Double) -> some View {
        HStack(spacing: 8) {
            Text(appLocalized(title))
            EditorSlider(value: amount, range: 0...1, resetValue: resetValue, formatValue: {
                $0.formatted(.percent.precision(.fractionLength(0)))
            }, showsFloatingValue: false)
            .accessibilityLabel(appLocalized(title))
            Text(amount.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().frame(width: 34, alignment: .trailing)
        }
        .font(.appUI(size: 12)).padding(.horizontal, 10)
    }
}

struct CameraResolutionChoices: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let choices: [CameraCaptureResolution?] = [nil] + model.availableCameraResolutions.map(Optional.some)
        let selected = model.configuration.cameraCaptureResolution?.qualitySize
        if choices.count <= 4 && choices.allSatisfy({ ($0?.resolutionLabel.count ?? 0) <= 5 }) {
            EditorSegmentedControl(options: choices, title: { $0?.resolutionLabel ?? "自动" },
                selection: Binding(get: { selected }, set: { choice in
                    if choice != selected { model.selectCameraCaptureResolution(choice) }
                }))
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    RecorderChoiceRow(title: "自动", selected: selected == nil) {
                        if selected != nil { model.selectCameraCaptureResolution(nil) }
                    }
                    ForEach(model.availableCameraResolutions) { size in
                        RecorderChoiceRow(title: size.resolutionLabel, selected: size == selected) {
                            if size != selected { model.selectCameraCaptureResolution(size) }
                        }
                    }
                }
            }
            .frame(height: min(CGFloat(choices.count) * 36, 180))
        }
    }
}

@MainActor
final class CameraStudioWindowController: NSWindowController, NSWindowDelegate {
    private let model: AppModel
    private var formatObservation: AnyCancellable?
    private let frameName = "DogSC.CameraStudio"
    private var hasUserFrame = false

    init(model: AppModel, screen: NSScreen?) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 405 + CameraStudioView.headerHeight + CameraStudioView.footerHeight),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = appLocalized("摄像头录制")
        window.identifier = NSUserInterfaceItemIdentifier("recorder.cameraStudio")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.contentMinSize = CGSize(width: 340, height: 300)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CameraStudioView(model: model).ignoresSafeArea().appControlFocusAppearance())
        window.delegate = self
        if window.setFrameUsingName(frameName) {
            hasUserFrame = true
            window.setFrameAutosaveName(frameName)
        } else if let screen {
            let frame = window.frame
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - frame.width / 2,
                                          y: screen.visibleFrame.midY - frame.height / 2))
        } else { window.center() }
        formatObservation = model.$cameraRuntimeFormat.compactMap { format -> CGFloat? in
            guard let format, format.height > 0, format.width > 0 else { return nil }
            return CGFloat(format.width) / CGFloat(format.height)
        }.removeDuplicates().sink { [weak self] ratio in self?.fitSource(ratio) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func fitSource(_ ratio: CGFloat) {
        guard !hasUserFrame, let window, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
              let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let chrome = CameraStudioView.headerHeight + CameraStudioView.footerHeight
        let width = min(720, visible.width - 20, (visible.height - chrome - 28) * ratio)
        let size = CGSize(width: max(width, window.contentMinSize.width), height: width / ratio + chrome)
        let old = window.frame
        let target = NSRect(x: old.midX - size.width / 2, y: old.midY - size.height / 2,
                            width: size.width, height: size.height)
        window.setFrame(window.constrainFrameRect(target, to: window.screen), display: true)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !hasUserFrame, let window, !window.styleMask.contains(.fullScreen) else { return }
        hasUserFrame = true
        window.saveFrame(usingName: frameName)
        window.setFrameAutosaveName(frameName)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        switch model.phase {
        case .recording: model.stopRecording(); return false
        case .preparing:
            model.cancelRecordingCountdown()
            return false
        case .finishing: return false
        default: model.leaveCameraStudio(); return true
        }
    }
}

private struct CameraStudioView: View {
    static let headerHeight: CGFloat = 48
    static let footerHeight: CGFloat = 62
    @ObservedObject var model: AppModel
    @State private var settingsOpen = false
    @State private var pendingTakeAction: AppDialog?
    @AppStorage("cameraStudio.prompter.open") private var prompterOpen = RecorderMemoController.shared.isVisible
    private var ready: Bool { model.phase == .setup && model.recorderStartAvailability == .ready }
    private var recording: Bool { model.phase == .recording }
    private var busy: Bool { model.phase == .preparing || model.phase == .finishing }

    var body: some View {
        GeometryReader { bounds in studio(width: bounds.size.width) }
            .appDialog($pendingTakeAction)
            .onChange(of: model.phase) { if !recording { pendingTakeAction = nil } }
    }

    private func studio(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Color.clear.frame(width: 74)
                Spacer(minLength: 0)
                if recording {
                    HStack(spacing: 8) {
                        RecorderTakeIndicator(state: model.isRecordingPaused ? .paused : .live)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let seconds = Int(model.elapsedRecordingTime(at: context.date))
                            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
                        }
                        .font(.appUI(size: 15, weight: .semibold))
                    }
                } else {
                    cameraChoice
                }
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    prompterButton
                    EditorAppearanceToggleButton()
                }
                .frame(width: 74)
            }
            .padding(.horizontal, 10).frame(height: Self.headerHeight)
            ZStack {
                Color.black
                RecorderCameraPreview(sink: model.studioCameraFrameSink, mirrored: model.recordingCameraMirrored)
                if let error = model.errorMessage, model.phase == .setup {
                    Text(appLocalized(error)).multilineTextAlignment(.center).padding().foregroundStyle(.white)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10)).padding()
                } else if model.cameraRuntimeFormat == nil && !busy {
                    if model.configuration.recordsCamera {
                        ActivityRing(tint: .white)
                    } else {
                        VStack(spacing: 10) {
                            RecorderGlyph(.camera, 24, muted: true)
                            Text(appLocalized("未发现设备")).font(.appUI(size: 13, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                StudioPrompter(store: RecorderMemoController.shared.store,
                    microphone: model.microphoneRecorder,
                    phase: model.phase, discarding: model.recorderTransitionStage == .discardingRecording,
                    deviceID: model.cameraStudioIsPresented && (ready || recording) && !model.isRecordingPaused
                        && model.configuration.recordsMicrophone ? model.configuration.microphoneDeviceID : nil,
                    presented: $prompterOpen)
            }
            .coordinateSpace(name: "studio.preview")
            HStack(spacing: 0) {
                if case let .countdown(seconds) = model.recorderTransitionStage, model.phase == .preparing {
                    RecorderLeadInBar(seconds: seconds, cancel: model.cancelRecordingCountdown,
                                      skip: model.skipRecordingCountdown, embedded: true)
                        .fixedSize()
                        .frame(maxWidth: .infinity)
                } else if busy {
                    RecorderTakeIndicator(state: model.phase == .preparing ? .preparing : .finishing)
                    Text(model.recorderTransitionStage.title)
                        .font(.appUI(size: 13, weight: .medium)).padding(.leading, 10)
                } else {
                    microphoneControls.frame(width: 78, alignment: .leading)
                    Spacer(minLength: 6)
                    if recording {
                        Button { model.toggleRecordingPause() } label: {
                            RecorderGlyph(model.isRecordingPaused ? .play : .pause, 16)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(EditorToolbarPressButtonStyle())
                        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 8))
                        .disabled(model.isPauseTransitioning)
                        .accessibilityLabel(appLocalized(model.isRecordingPaused ? "继续录制" : "暂停录制"))
                        .help(appLocalized(model.isRecordingPaused ? "继续录制" : "暂停录制"))
                        .padding(.trailing, 10)
                    }
                    Button {
                        if recording { model.stopRecording() } else { model.startRecording() }
                    } label: {
                        RecorderTakeKey(stopping: recording)
                    }
                    .buttonStyle(RecorderPlainPressButtonStyle())
                    .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 12))
                    .disabled(!recording && !ready)
                    .opacity(recording || ready ? 1 : 0.5)
                    .accessibilityLabel(appLocalized(recording ? "结束录制" : "开始录制"))
                    .help(appLocalized(recording ? "结束录制" : "开始录制"))
                    Spacer(minLength: 6)
                    HStack(spacing: 6) {
                        if model.phase == .setup {
                            CameraMirrorButton(model: model)
                            settingsButton
                        } else if recording {
                            takeButton(.restart)
                            takeButton(.discard)
                        }
                    }
                    .frame(width: 78, alignment: .trailing)
                }
            }
            .padding(.horizontal, width < 450 ? 12 : 18).frame(height: Self.footerHeight)
        }
        .background(EditorTheme.toolSurface).foregroundStyle(EditorTheme.primaryText)
    }

    private var cameraChoice: some View {
        EditorActionMenu(title: "摄像头", items: model.availableCameras.map { device in
            .action(device.name, isOn: device.id == model.configuration.cameraDeviceID) {
                if model.phase == .setup, model.configuration.cameraDeviceID != device.id { model.selectCamera(device) }
            }
        }) {
            HStack(spacing: 7) {
                RecorderGlyph(.camera, 16)
                Text(model.configuration.cameraDeviceName ?? appLocalized("选择摄像头"))
                    .lineLimit(1).truncationMode(.middle)
                AppLineIcon(kind: .chevronDown, size: 12).foregroundStyle(EditorTheme.secondaryText)
            }
            .font(.appUI(size: 13, weight: .semibold))
            .padding(.horizontal, 6).frame(height: 30)
        }
        .accessibilityValue(model.configuration.cameraDeviceName ?? "")
        .disabled(model.phase != .setup || model.availableCameras.isEmpty)
    }

    private func takeButton(_ action: RecordingTakeAction) -> some View {
        Button { pendingTakeAction = action.confirmation(for: model) } label: {
            AppLineIcon(kind: action == .restart ? .refresh : .trash, size: 16).frame(width: 32, height: 32)
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 8))
        .disabled(model.isPauseTransitioning)
        .help(appLocalized(action.title)).accessibilityLabel(appLocalized(action.title))
    }

    private var prompterButton: some View {
        Button { prompterOpen.toggle() } label: {
            RecorderGlyph(.note, 16)
                .foregroundStyle(prompterOpen ? EditorTheme.focus : EditorTheme.primaryText)
                .frame(width: 32, height: 32)
                .background(prompterOpen ? EditorTheme.selectionWash : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 8))
        .help(appLocalized("提词器")).accessibilityLabel(appLocalized("提词器"))
        .accessibilityAddTraits(prompterOpen ? .isSelected : [])
    }

    private var settingsButton: some View {
        Button { settingsOpen.toggle() } label: {
            AppLineIcon(kind: .sliders, size: 17)
                .frame(width: 32, height: 32)
                .background(settingsOpen ? EditorTheme.selectionWash : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 8))
        .help(appLocalized("摄像头设置")).accessibilityLabel(appLocalized("摄像头设置"))
        .editorPopoverKeyboardEntry { settingsOpen = true }
        .editorPopover(isPresented: $settingsOpen, arrowEdge: .top, background: EditorTheme.panelRaised) {
            VStack(alignment: .leading, spacing: 10) {
                Text(appLocalized("摄像头设置")).font(.appUI(size: 15, weight: .semibold))
                CameraBeautyControls(model: model)
                Divider()
                HStack {
                    Text(appLocalized("采集分辨率")).font(.appUI(size: 12, weight: .medium))
                    Spacer(minLength: 4)
                    if let format = model.cameraRuntimeFormat {
                        Text(format.label).font(.appUI(size: 11)).monospacedDigit()
                            .foregroundStyle(EditorTheme.secondaryText)
                    }
                }
                CameraResolutionChoices(model: model)
                Divider()
                HStack {
                    Text(appLocalized("倒计时"))
                    Spacer(minLength: 4)
                    CountdownChoice()
                }
            }
            .foregroundStyle(EditorTheme.primaryText).padding(14).frame(width: 286)
        }
    }

    private var microphoneControls: some View {
        let selectedID = model.configuration.microphoneDeviceID
        let off = RecorderMenuItem.action("关闭", isOn: selectedID == nil) {
            if model.phase == .setup, selectedID != nil { model.selectMicrophone(nil) }
        }
        let devices = model.availableMicrophones.map { device in
            RecorderMenuItem.action(device.name, isOn: device.id == selectedID) {
                if model.phase == .setup, selectedID != device.id { model.selectMicrophone(device) }
            }
        }
        return HStack(spacing: 3) {
            EditorActionMenu(title: "麦克风", items: [off] + devices, arrowEdge: .top) {
                RecorderGlyph(.mic, 17, muted: !model.configuration.recordsMicrophone)
                    .frame(width: 28, height: 32)
            }
            .disabled(model.phase != .setup)
            .accessibilityValue(model.configuration.microphoneDeviceName ?? appLocalized("关闭"))
            if recording, let warning = model.microphoneInterruption {
                AppLineIcon(kind: .warning, size: 15).foregroundStyle(EditorTheme.destructiveText)
                    .help(warning).accessibilityLabel(warning)
            } else {
                StudioMicrophoneMeter(meter: model.microphoneInputLevel,
                                      active: model.configuration.recordsMicrophone && !model.isRecordingPaused)
            }
        }
    }
}

private struct StudioMicrophoneMeter: View {
    @ObservedObject var meter: LiveMicrophoneLevelState
    let active: Bool

    var body: some View {
        let level = active ? meter.value : 0
        HStack(spacing: 3) {
            ForEach(0..<4) { index in
                Capsule()
                    .fill(level > Double(index) / 4 + 0.02 ? EditorTheme.accent : EditorTheme.primaryText.opacity(0.18))
                    .frame(width: 4, height: level > Double(index) / 4 + 0.02 ? 12 : 4)
            }
        }
        .fixedSize()
        .help(appLocalized("麦克风实时音量"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("输入电平"))
        .accessibilityValue(level.formatted(.percent.precision(.fractionLength(0))))
    }
}
