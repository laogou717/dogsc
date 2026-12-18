import AppKit
import AVFoundation
import Combine
import RecorderCore
import SwiftUI

enum RecorderInputKind { case microphone, camera, systemAudio }

struct RecorderInputPopover: View {
    @ObservedObject var model: AppModel
    let kind: RecorderInputKind
    var source: RecorderSourceMode? = nil
    private var isDevice: Bool { source.map { $0 == .device } ?? (model.configuration.source == .device) }
    private var title: String {
        switch kind { case .microphone: "麦克风"; case .camera: "摄像头"; case .systemAudio: isDevice ? "设备声音" : "系统声音" }
    }
    private var isOn: Bool {
        switch kind { case .microphone: model.configuration.recordsMicrophone; case .camera: model.configuration.recordsCamera; case .systemAudio: model.configuration.recordsSystemAudio }
    }
    private var enabled: Binding<Bool> {
        Binding(get: { isOn }, set: { value in
            switch kind {
            case .microphone: model.setDefaultMicrophoneRecordingEnabled(value)
            case .camera: model.selectCamera(value ? model.preferredStudioCamera : nil)
            case .systemAudio: model.setDefaultSystemAudioRecordingEnabled(value)
            }
        })
    }
    @State private var expandedDevices = false
    @State private var expandedResolution = false

    var body: some View {
        RecorderPopoverSurface {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Toggle(appLocalized(title), isOn: enabled)
                        .toggleStyle(RecorderInputToggleStyle(title: appLocalized(title)))
                        .font(.appUI(size: 14, weight: .semibold))
                    RecorderTrayCloseButton()
                }
                .padding(.horizontal, 8).frame(height: 32)
                switch kind {
                case .microphone: microphone
                case .camera: camera
                case .systemAudio: systemAudio
                }
            }
            .animation(RecorderMotion.settle, value: isOn)
        }
        // The list is always current when it opens; nobody should have to ask.
        .onAppear { if kind != .systemAudio { model.refreshCaptureDevicesInBackground() } }
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 4) {
            deviceList(model.availableMicrophones, selectedID: model.configuration.microphoneDeviceID, action: model.selectMicrophone)
            if model.configuration.recordsMicrophone {
                RecorderLevelWave(meter: model.microphoneInputLevel)
                    .frame(height: 40)
                    .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 6)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityLabel(appLocalized("输入电平"))
            }
        }
    }

    private var camera: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            Button {
                expandedDevices.toggle()
            } label: {
                HStack(spacing: 10) {
                    AppLineIcon(kind: isOn ? .check : .camera, size: 16)
                        .foregroundStyle(isOn ? EditorTheme.focus : EditorTheme.secondaryText)
                    Text(model.configuration.cameraDeviceName ?? appLocalized("选择摄像头"))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    AppLineIcon(kind: expandedDevices ? .chevronUp : .chevronDown, size: 12)
                        .font(.caption).foregroundStyle(EditorTheme.secondaryText)
                }
                .font(.appUI(size: 13, weight: .medium))
                .padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expandedDevices {
                deviceList(model.availableCameras, selectedID: model.configuration.cameraDeviceID) { device in
                    model.selectCamera(device)
                    expandedDevices = false
                }
            }
            if isOn {
                ZStack(alignment: .bottomTrailing) {
                    RecorderCameraPreview(sink: model.configurationCameraFrameSink, mirrored: model.recordingCameraMirrored)
                    if model.cameraRuntimeFormat == nil {
                        ActivityRing().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Button { expandedResolution.toggle() } label: {
                        HStack(spacing: 4) {
                            Text(model.cameraRuntimeFormat?.resolution.aspectRatioLabel ?? appLocalized("自动"))
                            AppLineIcon(kind: .chevronDown, size: 10)
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain).help(appLocalized("采集分辨率")).padding(6)
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 8)
                if expandedResolution { CameraResolutionChoices(model: model) }
                RecorderSaveToggleRow(title: "镜像", symbol: "flip.horizontal",
                                      isOn: $model.recordingCameraMirrored)
                CameraBeautyControls(model: model)
            }
            Divider()
            RecorderSaveActionRow(title: "单独录制摄像头…", symbol: "video") {
                RecorderPopoverPresenter.shared.dismissAndPerform { model.openCameraStudio() }
            }
        }
    }

    private var systemAudio: some View {
        VStack(alignment: .leading, spacing: 2) {
            if isDevice {
                Text("录制所选设备的声音").foregroundStyle(EditorTheme.secondaryText).padding(.horizontal, 10).padding(.vertical, 6)
            } else {
                RecorderChoiceRow(title: "全部系统声音", selected: model.configuration.systemAudioScope == .all, isAlternative: true) {
                    model.setDefaultSystemAudioRecordingEnabled(true, scope: .all)
                }
                RecorderChoiceRow(title: "所选窗口 App", selected: model.configuration.systemAudioScope == .selectedApplication,
                                  enabled: model.configuration.selectedApplicationBundleIdentifier != nil,
                                  subtitle: model.configuration.selectedApplicationName, isAlternative: true) {
                    model.setDefaultSystemAudioRecordingEnabled(true, scope: .selectedApplication)
                }
            }
        }.disabled(!model.configuration.recordsSystemAudio).opacity(model.configuration.recordsSystemAudio ? 1 : 0.4)
    }

    private func deviceList(_ devices: [CaptureDeviceInfo], selectedID: String?, action: @escaping (CaptureDeviceInfo?) -> Void) -> some View {
        VStack(spacing: 2) {
            if devices.isEmpty {
                Text("未发现设备").foregroundStyle(EditorTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
            }
            ForEach(devices) { device in
                RecorderChoiceRow(title: device.name, selected: selectedID == device.id, isAlternative: true) { action(device) }
            }
        }
    }
}

/// The last couple of seconds of the microphone, scrolling. Quiet rooms draw
/// a resting line; speech draws itself.
struct RecorderLevelWave: View {
    /// Only the 20 Hz clock reads `meter.value`; observing `meter` here would
    /// double-invalidate the waveform view on every audio meter sample.
    let meter: LiveMicrophoneLevelState
    @State private var samples = [Double](repeating: 0, count: 44)
    private let clock = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        Canvas { context, size in
            let count = samples.count
            guard count > 1, size.width > 0, size.height > 0 else { return }
            let spacing: CGFloat = 2.5
            let barWidth = max(1, (size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            for index in 0..<count {
                let value = samples[index]
                let barHeight = max(2.5, size.height * min(1, value * 1.5))
                let x = CGFloat(index) * (barWidth + spacing)
                let y = (size.height - barHeight) * 0.5
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)
                let baseColor = value > 0.03 ? EditorTheme.accent : EditorTheme.tertiaryText
                let opacity = 0.35 + 0.65 * Double(index) / Double(count - 1)
                context.fill(path, with: .color(baseColor.opacity(opacity)))
            }
        }
        .onReceive(clock) { _ in
            var next = samples
            next.removeFirst()
            next.append(min(max(meter.value, 0), 1))
            samples = next
        }
    }
}

/// Everything that is not needed for every take: where it goes, how it is
/// encoded, old projects, the memo, and the way out. Controls explain
/// themselves; there are no captions.
struct RecorderSavePopover: View {
    private static var expand: Animation? {
        RecorderMotion.reduces ? nil : .timingCurve(0.2, 0, 0, 1, duration: 0.24)
    }
    @ObservedObject var model: AppModel
    let mode: CaptureSource
    @ObservedObject private var memo = RecorderMemoController.shared
    @AppStorage(AppPreferences.compactWindowRecordingKey) private var compactHEVCWindow = false
    @AppStorage("cameraStudio.prompter.open") private var studioPrompt = RecorderMemoController.shared.isVisible
    @AppStorage(RecorderCountdown.openEditor) private var opensEditor = false
    @State private var showsFile = false
    @AppStorage(AppPreferences.recordingFrameRateKey) private var frameRate = OutputFrameRate.fps60.rawValue
    @State private var expandedQuality = false
    @Namespace private var codecSelection
    var body: some View {
        RecorderPopoverSurface(width: 312) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if showsFile {
                        Button { showsFile = false } label: {
                            AppLineIcon(kind: .chevronLeft, size: 14)
                                .frame(width: 24, height: 26)
                        }
                        .buttonStyle(EditorToolbarPressButtonStyle())
                        .accessibilityLabel(appLocalized("返回"))
                    }
                    Text(appLocalized(showsFile ? "文件与画质" : "录制设置"))
                        .id(showsFile).transition(.monoReplacement)
                        .font(.appUI(size: 14, weight: .semibold))
                    Spacer()
                    RecorderTrayCloseButton()
                }
                .padding(.horizontal, 8).frame(height: 30)
                Group {
                    if showsFile { filePage } else { overview }
                }
                .id(showsFile)
                .transition(.monoReplacement)
            }
            .animation(RecorderMotion.reduces ? nil : RecorderMotion.settle, value: showsFile)
        }
    }

    private var needsScreenPermission: Bool {
        mode.capturesDesktop && !model.captureReadiness.hasScreenRecordingPermission
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let mode = mode.pickerMode, mode.allowsFraming {
                Button {
                    RecorderPopoverPresenter.shared.dismissAndPerform {
                        model.selectCaptureSource(mode, intent: .frame)
                    }
                } label: {
                    RecorderFramingLabelView(label: RecorderFramingLabel(mode: mode, setup: model.captureSetup))
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(EditorToolbarPressButtonStyle())
                rule
            }
            RecorderSaveActionRow(title: "文件与画质", symbol: "folder",
                                  detail: mode == .device ? nil : model.configuration.captureCodec.rawValue) {
                showsFile = true
            }
            if mode == .cameraOnly {
                RecorderSaveToggleRow(title: "提词器", symbol: "note.text", isOn: $studioPrompt)
            } else {
                RecorderSaveActionRow(title: "提词器", symbol: "note.text",
                                      detail: memo.isVisible ? "开关状态 · 开启" : "开关状态 · 关闭") {
                    RecorderPopoverPresenter.shared.dismissAndPerform { WindowCoordinator.toggleRecorderMemo() }
                }
            }
            if mode.offersCountdown {
                rule
                HStack {
                    Text(appLocalized("倒计时"))
                    Spacer(minLength: 4)
                    CountdownChoice()
                }.padding(.horizontal, 8).frame(minHeight: 38)
            }
            if mode.capturesDesktop {
                RecorderCadenceRow(setup: model.captureSetup, frameRate: $frameRate)
                RecordingPointerChoice(inRecorder: true)
                if mode != .window {
                    RecorderSaveToggleRow(title: "隐藏桌面文件",
                        isOn: Binding(get: { model.configuration.hidesDesktopFiles }, set: { model.setHidesDesktopFiles($0) }))
                    RecorderSaveToggleRow(title: "隐藏 Dock",
                        isOn: Binding(get: { model.configuration.hidesDock }, set: { model.setHidesDock($0) }))
                }
            }
            RecorderSaveToggleRow(title: "录完直接进入剪辑台", isOn: $opensEditor)
            if let warning = model.captureReadiness.frameRateWarningText, mode.capturesDesktop {
                Text(warning).font(.appUI(size: 11)).foregroundStyle(EditorTheme.secondaryText)
                    .padding(.horizontal, 8).padding(.top, 4)
            }
            if !model.recoverableProjects.isEmpty || needsScreenPermission {
                rule
                if !model.recoverableProjects.isEmpty {
                    projectAction("恢复中断录制", symbol: "arrow.counterclockwise") { model.recoverMostRecentProject() }
                }
                if needsScreenPermission {
                    projectAction("打开录屏权限设置", symbol: "lock.shield") { model.openScreenRecordingSettings() }
                }
            }
            rule
            HStack(spacing: 3) {
                EditorAppearanceToggleButton()
                Button {
                    RecorderPopoverPresenter.shared.dismissAndPerform { WindowCoordinator.showRecorderHome() }
                } label: {
                    HStack(spacing: 5) {
                        AppLineIcon(kind: .chevronLeft, size: 12)
                        Text(appLocalized("主页"))
                    }.padding(.horizontal, 6).frame(height: 30)
                }.buttonStyle(EditorToolbarPressButtonStyle())
                Menu {
                    if WindowCoordinator.activeEditorModel != nil || !model.recentProjects.isEmpty {
                        Button(appLocalized("打开其他项目…")) { run { model.openProjectPicker() } }
                    }
                    if mode != .cameraOnly {
                        Button(appLocalized("单独录制摄像头…")) { run { model.openCameraStudio() } }
                    }
                    Button(appLocalized("设置…")) { run { AppSettingsWindowController.shared.show() } }
                    Divider()
                    Button(appLocalized("退出DogSC")) { run { NSApplication.shared.terminate(nil) } }
                } label: {
                    Text("•••").font(.appUI(size: 11, weight: .semibold)).foregroundStyle(EditorTheme.secondaryText)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(minWidth: 28)
                .accessibilityLabel(appLocalized("更多操作"))
                Spacer(minLength: 0)
                let latest = WindowCoordinator.activeEditorModel?.currentSession?.packageURL ?? model.recentProjects.first
                Button {
                    run {
                        if let latest { model.requestOpenProject(at: latest) }
                        else { model.openProjectPicker() }
                    }
                } label: {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: latest == nil ? .folder : .editorLayout, size: 14)
                        Text(appLocalized(latest == nil ? "打开项目…" : "继续剪辑"))
                            .lineLimit(1).minimumScaleFactor(0.84)
                    }
                }
                .buttonStyle(AppSheetButtonStyle())
                .help(latest?.deletingPathExtension().lastPathComponent ?? appLocalized("打开项目…"))
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
        }
    }

    private func run(_ action: @escaping @MainActor () -> Void) {
        RecorderPopoverPresenter.shared.dismissAndPerform(action)
    }

    private var filePage: some View {
        VStack(alignment: .leading, spacing: 4) {
            RecorderSaveActionRow(title: model.recordingDestinationName, symbol: "folder.fill") { [model] in
                model.chooseProjectsFolder()
            }
            TextField("自动命名", text: $model.recordingTitleDraft)
                .textFieldStyle(.plain).padding(.horizontal, 12).frame(height: 34)
                .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 6).padding(.vertical, 4)
                .accessibilityLabel(appLocalized("文件名"))
            if mode != .device {
                HStack(spacing: 0) {
                    ForEach(CaptureCodec.allCases) { codec in
                        let selected = model.configuration.captureCodec == codec
                        Button { model.captureSetup.setCaptureCodec(codec) } label: {
                            Text(codec == .proRes422 ? "ProRes" : codec.rawValue)
                                .font(.appUI(size: 12, weight: .medium))
                                .foregroundStyle(selected ? EditorTheme.primaryText : EditorTheme.secondaryText)
                                .frame(maxWidth: .infinity).frame(height: 30)
                                .background {
                                    if selected {
                                        EditorRaisedThumb(shape: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .matchedGeometryEffect(id: "codec", in: codecSelection)
                                    }
                                }
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(RecorderPlainPressButtonStyle())
                        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityValue(selected ? appLocalized("已选择") : "")
                    }
                }
                .padding(2)
                .background(EditorTheme.inset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 6).padding(.vertical, 4)
                .animation(RecorderMotion.quick, value: model.configuration.captureCodec)

                Button {
                    withAnimation(Self.expand) { expandedQuality.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        EditorSymbol("sparkles.tv", size: 13).font(.system(size: 13, weight: .medium)).frame(width: 18)
                            .foregroundStyle(EditorTheme.secondaryText)
                        Text(appLocalized(model.configuration.captureResolutionLimit.rawValue))
                        Spacer()
                        EditorSymbol("chevron.down", size: 9).font(.system(size: 9, weight: .bold))
                            .foregroundStyle(EditorTheme.tertiaryText)
                            .rotationEffect(.degrees(expandedQuality ? 180 : 0))
                    }
                    .font(.appUI(size: 13)).padding(.horizontal, 8).frame(height: 36)
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(RecorderPlainPressButtonStyle())
                .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(appLocalized("画质"))
                if expandedQuality {
                    VStack(spacing: 2) {
                        ForEach(CaptureResolutionLimit.allCases) { limit in
                            RecorderChoiceRow(title: limit.rawValue, selected: model.configuration.captureResolutionLimit == limit, isAlternative: true) {
                                model.captureSetup.setResolutionLimit(limit)
                                withAnimation(Self.expand) { expandedQuality = false }
                            }
                        }
                    }
                    .padding(.leading, 20)
                    // Rows fade in place while the rows below make room;
                    // nothing slides over the label above (EDT-065).
                    .transition(RecorderMotion.reduces ? .identity : .asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.16).delay(0.08)),
                        removal: .opacity.animation(.easeOut(duration: 0.08))))
                }
                if mode == .window && model.configuration.captureCodec == .hevc {
                    RecorderSaveToggleRow(title: "窗口录制节省空间", symbol: "internaldrive", isOn: $compactHEVCWindow)
                        .help(appLocalized("仅用于 HEVC 单窗口录制。保持分辨率和帧率，压缩更强，细节可能略有损失。"))
                }
            }
        }
    }

    private var rule: some View {
        Rectangle().fill(EditorTheme.hairline).frame(height: 1).padding(.horizontal, 8).padding(.vertical, 6)
    }

    private func projectAction(_ title: String, symbol: String, enabled: Bool = true, action: @escaping @MainActor () -> Void) -> some View {
        RecorderSaveActionRow(title: title, symbol: symbol, enabled: enabled, showsChevron: false) {
            RecorderPopoverPresenter.shared.dismissAndPerform(action)
        }
    }
}

struct RecorderCameraPreview: NSViewRepresentable {
    let sink: ImmediateCameraPreviewFrameSink
    let mirrored: Bool
    func makeNSView(context: Context) -> RecorderCameraPreviewView { RecorderCameraPreviewView(sink: sink) }
    func updateNSView(_ view: RecorderCameraPreviewView, context: Context) {
        guard view.mirrored != mirrored else { return }
        view.mirrored = mirrored
        view.needsLayout = true
    }
    static func dismantleNSView(_ view: RecorderCameraPreviewView, coordinator: ()) { view.releasePreview() }
}
final class RecorderCameraPreviewView: NSView {
    private let previewDisplay: LiveCameraPreviewDisplay
    private var displayLayer: CALayer { previewDisplay.container }
    var mirrored = true
    init(sink: ImmediateCameraPreviewFrameSink) {
        previewDisplay = LiveCameraPreviewDisplay(sink: sink, gravity: .resizeAspect)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = SkyInk.title.withAlphaComponent(0.06).cgColor
        layer?.addSublayer(displayLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = SkyInk.title.withAlphaComponent(0.06).cgColor
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        displayLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(CGAffineTransform(scaleX: mirrored ? -1 : 1, y: 1))
        CATransaction.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        previewDisplay.observe(window)
    }

    func releasePreview() { previewDisplay.observe(nil) }
}

private struct RecorderCadenceRow: View {
    @ObservedObject var setup: CaptureSetupController
    @Binding var frameRate: Int

    private var estimate: Int64 {
        var configuration = setup.configuration
        configuration.source = .display
        configuration.captureFrameRate = CaptureStreamTimingPolicy.target(frameRate)
        let display = setup.availableDisplays.first(where: { $0.id == configuration.displayID }) ?? setup.availableDisplays.first
        guard let display else { return setup.readiness.estimatedOneMinuteBytes }
        return CaptureReadiness.estimatedMinute(configuration: configuration, display: display)
    }

    var body: some View {
        HStack(spacing: EditorInterfaceSpacing.controlGap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(appLocalized("帧率"))
                    .font(.appUI(size: 13)).foregroundStyle(EditorTheme.primaryText)
                Text(String(format: appLocalized("按整屏约 %@/分钟"),
                    ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file)))
                    .font(EditorTypography.helper.monospacedDigit())
                    .foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.84)
            }
            Spacer(minLength: 0)
            AppSegmentedChoice(options: [30, 60], selection: $frameRate, label: { "\($0) fps" }, optionMinWidth: 64)
                .fixedSize()
                .accessibilityLabel(appLocalized("录制帧率"))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .help(appLocalized("30 帧适合讲解，60 帧适合快速运动。空间按录屏主轨估算，实际大小随内容变化。"))
        .onAppear { setup.refreshReadiness() }
        .onChange(of: frameRate) { _, _ in setup.refreshReadiness() }
    }
}
