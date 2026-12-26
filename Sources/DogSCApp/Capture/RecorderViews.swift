import AppKit
import RecorderCore
import SwiftUI

let dividerColor = EditorTheme.hairline

struct RecordingQualityWarningPresentation: Equatable, Sendable {
    let title: String
    let recentDroppedFramesText: String
    let recentWriteHealthText: String
    let droppedFramesText: String

    var helpText: String {
        [
            title,
            recentDroppedFramesText,
            recentWriteHealthText,
            droppedFramesText,
            appLocalized("这是画面写入提示，与麦克风录音无关。"),
        ]
            .joined(separator: appLocalized("；"))
    }

    static func make(
        recentWrittenFrames: Int,
        recentDroppedFrames: Int,
        recentElapsed: TimeInterval,
        totalDroppedFrames: Int
    ) -> Self {
        let recentTotal = max(recentWrittenFrames + recentDroppedFrames, 1)
        let dropRatio = Double(recentDroppedFrames) / Double(recentTotal)
        return Self(
            title: appLocalized("画面写入出现丢帧"),
            recentDroppedFramesText: String(
                format: appLocalized("最近 %.1f 秒明确丢弃 %d 帧"),
                max(recentElapsed, 0),
                recentDroppedFrames
            ),
            recentWriteHealthText: String(
                format: appLocalized("同期成功写入 %d 帧 · 丢弃比例 %.1f%%"),
                recentWrittenFrames,
                dropRatio * 100
            ),
            droppedFramesText: String(format: appLocalized("本次录制累计明确丢弃 %ld 帧"), totalDroppedFrames)
        )
    }
}

struct RecordingQualityWarningMonitor: Equatable, Sendable {
    private(set) var warning: RecordingQualityWarningPresentation?
    private var previousMeasurement: FrameRateMeasurement?
    private var consecutiveDropWindows = 0
    private var healthyWindowsAfterWarning = 0

    /// A single isolated dropped frame remains in the project diagnostics but
    /// does not interrupt the user. A visible warning requires either a real
    /// burst or explicit drops in two consecutive measurement windows.
    private static let immediateBurstFrameCount = 3
    private static let immediateBurstRatio = 0.05
    private static let healthyWindowsToClear = 5

    mutating func consume(
        measurement: FrameRateMeasurement?,
        isPaused: Bool
    ) {
        guard let measurement else {
            self = Self()
            return
        }
        guard !isPaused else {
            previousMeasurement = measurement
            consecutiveDropWindows = 0
            return
        }
        guard let previousMeasurement,
              measurement.elapsed >= previousMeasurement.elapsed,
              measurement.deliveredFrames >= previousMeasurement.deliveredFrames,
              measurement.writerDroppedFrames >= previousMeasurement.writerDroppedFrames
        else {
            self.previousMeasurement = measurement
            consecutiveDropWindows = 0
            return
        }

        let recentElapsed = measurement.elapsed - previousMeasurement.elapsed
        let recentWrittenFrames = measurement.deliveredFrames
            - previousMeasurement.deliveredFrames
        let recentDroppedFrames = measurement.writerDroppedFrames
            - previousMeasurement.writerDroppedFrames
        self.previousMeasurement = measurement

        guard recentDroppedFrames > 0 else {
            consecutiveDropWindows = 0
            guard warning != nil else { return }
            healthyWindowsAfterWarning += 1
            if healthyWindowsAfterWarning >= Self.healthyWindowsToClear {
                warning = nil
                healthyWindowsAfterWarning = 0
            }
            return
        }

        consecutiveDropWindows += 1
        healthyWindowsAfterWarning = 0
        let recentTotal = max(recentWrittenFrames + recentDroppedFrames, 1)
        let recentDropRatio = Double(recentDroppedFrames) / Double(recentTotal)
        let isImmediateBurst = recentDroppedFrames >= Self.immediateBurstFrameCount
            || (recentDroppedFrames >= 2
                && recentDropRatio >= Self.immediateBurstRatio)
        guard warning != nil || isImmediateBurst || consecutiveDropWindows >= 2 else {
            return
        }
        warning = RecordingQualityWarningPresentation.make(
            recentWrittenFrames: recentWrittenFrames,
            recentDroppedFrames: recentDroppedFrames,
            recentElapsed: recentElapsed,
            totalDroppedFrames: measurement.writerDroppedFrames
        )
    }
}

struct SetupView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        RecorderSetupSurface(model: model)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RecorderAccessibilityID.phaseSetup)
        .onAppear {
            model.refreshRecentProjects()
            model.refreshCaptureReadiness()
            model.refreshCaptureDevicesInBackground()
        }
        .appDialog(isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) { setupErrorDialog }
    }

    private var setupErrorDialog: AppDialog {
        let message = model.errorMessage ?? "未知错误"
        let recovery = RecorderSetupErrorRecovery.forMessage(message)
        let actions: [AppDialog.Action]
        if recovery == .replacedBuild {
            return AppDialog(title: "DogSC 已更新", message: message, symbol: "arrow.clockwise", actions: [
                .init(id: "later", title: "稍后", role: .cancel),
                .init(id: "reopen", title: "打开新版", role: .primary) { _ in model.openUpdatedRecorder() }
            ])
        } else if recovery == .screenRecording {
            actions = [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "settings", title: "打开系统设置", role: .primary) { _ in
                    model.openRequiredPermissionSettings(.screenRecording)
                }
            ]
        } else if recovery == .projectFolder {
            actions = [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "default", title: "使用默认位置") { _ in
                    UserDefaults.standard.removeObject(forKey: ProjectStore.projectsFolderDefaultsKey)
                    model.refreshRecentProjects()
                },
                .init(id: "choose", title: "重新选择文件夹…", role: .primary) { _ in model.chooseProjectsFolder() }
            ]
        } else if recovery == .camera {
            actions = [
                .init(id: "cancel", title: "暂不使用摄像头", role: .cancel) { _ in model.selectCamera(nil) },
                .init(id: "settings", title: "打开系统设置", role: .primary) { _ in model.openCameraPrivacySettings() }
            ]
        } else if recovery == .microphone {
            actions = [
                .init(id: "cancel", title: "暂不使用麦克风", role: .cancel) { _ in model.selectMicrophone(nil) },
                .init(id: "settings", title: "打开系统设置", role: .primary) { _ in model.openMicrophonePrivacySettings() }
            ]
        } else {
            actions = [.init(id: "acknowledge", title: "知道了", role: .primary)]
        }
        return AppDialog(title: "操作未完成", message: message, symbol: "exclamationmark.circle", actions: actions)

    }

}

private struct RecorderKeyboardIndicator: View {
    let signal: RecordingKeyboardSignal

    private var explanation: String {
        if signal.secureInput { return appLocalized("安全输入期间暂停记录键盘提示") }
        switch signal.issue {
        case .accessibility: return appLocalized("没有辅助功能权限，按键记录未启动。请在系统设置中允许 DogSC 使用辅助功能。")
        case .monitor: return appLocalized("按键记录未启动，本次录屏仍会继续。")
        case .focus: return appLocalized("未能确认当前输入框可编辑，已跳过本次按键。")
        case nil: return appLocalized("键盘变蓝表示已记录。盾牌表示安全输入已暂停记录。")
        }
    }

    var body: some View {
        let warning = signal.issue != nil && !signal.secureInput
        AppLineIcon(kind: signal.secureInput ? .shield : (warning ? .warning : .keyboard), size: 16)
            .foregroundStyle(signal.lit ? EditorTheme.focus :
                (warning && signal.issue != .focus ? EditorTheme.destructiveText : EditorTheme.secondaryText))
            .frame(width: RecorderIslandLayout.keyboardWidth, height: 22)
            .background(signal.lit ? EditorTheme.selectionWash : .clear,
                        in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
            .animation(SpringMotion.hover, value: signal.lit)
            .help(explanation)
            .accessibilityElement()
            .accessibilityLabel(appLocalized("记录键盘提示"))
            .accessibilityValue(signal.secureInput || warning ? explanation : appLocalized(signal.lit ? "正在输入" : "等待输入"))
            .accessibilityIdentifier("recorder.recording.keyboard")
    }
}

struct RecordingBar: View {
    @ObservedObject var model: AppModel
    @State private var pendingAction: AppDialog?
    @State private var qualityWarningMonitor = RecordingQualityWarningMonitor()
    @State private var compact = false

    init(model: AppModel, initiallyCompact: Bool = false) {
        self.model = model
        _compact = State(initialValue: initiallyCompact)
    }

    private var hasWarning: Bool {
        qualityWarningMonitor.warning != nil || model.microphoneInterruption != nil
    }

    private var mini: Bool { compact && !hasWarning }

    var body: some View {
        let keyboard = model.pointerRecorder.keyboardSignal
        let target = RecorderIslandLayout.liveSize(compact: mini, warning: qualityWarningMonitor.warning != nil,
                                                   keyboard: keyboard.enabled)
        GeometryReader { geometry in
            let expansion = RecorderIslandLayout.expansion(at: geometry.size.width, keyboard: keyboard.enabled)
            let buttonSide = 28 + 8 * expansion
            HStack(spacing: 0) {
                recordingStatus(expansion)
                    .padding(.leading, 4 + 4 * expansion)
                if keyboard.enabled { RecorderKeyboardIndicator(signal: keyboard) }
                liveTools(expansion)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                stopButton(side: buttonSide)
                    .padding(.leading, 4 + 2 * expansion)
                RecorderDragGrip(height: buttonSide + 4)
                    .padding(.trailing, 4 + 2 * expansion)
            }
            .frame(height: geometry.size.height)
        }
        .frame(idealWidth: target.width, idealHeight: target.height)
        .preference(key: RecorderBarSize.self, value: target)
        .onChange(of: hasWarning) { _, warning in if warning { compact = false } }
        .foregroundStyle(EditorTheme.primaryText)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RecorderAccessibilityID.phaseRecording)
        .appDialog($pendingAction)
        .appDialog(isPresented: Binding(
            get: { model.errorMessage.map(RecorderSetupErrorRecovery.isSurfaceUpdateErrorMessage) == true },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            AppDialog(title: "无法更新录制画面", message: model.errorMessage ?? "未知错误",
                      symbol: "exclamationmark.circle",
                      actions: [.init(id: "acknowledge", title: "知道了", role: .primary)])
        }
        .onAppear {
            qualityWarningMonitor.consume(
                measurement: model.recorder.liveMeasurement,
                isPaused: model.isRecordingPaused
            )
        }
        .onChange(of: model.recorder.liveMeasurement) { _, measurement in
            qualityWarningMonitor.consume(
                measurement: measurement,
                isPaused: model.isRecordingPaused
            )
        }
        .onChange(of: model.isRecordingPaused) { _, isPaused in
            qualityWarningMonitor.consume(
                measurement: model.recorder.liveMeasurement,
                isPaused: isPaused
            )
        }
    }

    @ViewBuilder private func liveTools(_ expansion: CGFloat) -> some View {
        // Reveal a tool only once there is room for its symbol. The clock,
        // stop button and drag target stay interactive throughout.
        if expansion < 0.34 {
            pauseButton(side: 30)
                .opacity(min(1, (0.34 - expansion) * 4))
        } else {
            HStack(spacing: 0) {
                signal.frame(width: 28, alignment: .center)
                    .opacity(min(1, (expansion - 0.34) * 4))
                recordingQualityWarning
                RecorderMemoButton(size: 36)
                    .opacity(min(1, (expansion - 0.34) * 4))
                if expansion > 0.58 {
                    pauseButton(side: 36)
                        .opacity(min(1, (expansion - 0.58) * 5))
                }
                if expansion > 0.88 {
                    RecorderPopoverButton(id: "recording-more", title: "更多录制操作", width: 32, height: 36) {
                        RecorderGlyph(.dots, 15).foregroundStyle(EditorTheme.secondaryText)
                    } panel: { RecorderActionList(title: "录制操作", items: recordingMenuItems) }
                    .opacity(min(1, (expansion - 0.88) * 9))
                }
            }
            .fixedSize()
        }
    }

    private func recordingStatus(_ expansion: CGFloat) -> some View {
        let name = model.isRecordingPaused ? "已暂停" : "录制中"
        let hint = hasWarning ? "" : appLocalized(mini ? "展开录制条" : "收起录制条")
        return Button {
            guard !hasWarning else { return }
            RecorderPopoverPresenter.shared.dismiss()
            compact.toggle()
        } label: {
            HStack(spacing: 5 + 4 * expansion) {
                RecorderTakeIndicator(state: model.isRecordingPaused ? .paused : .live)
                    .scaleEffect((14 + 4 * expansion) / 18)
                    .frame(width: 14 + 4 * expansion)
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let elapsed = elapsedText(at: context.date)
                    Text(elapsed)
                        .font(.system(size: 13 + 2 * expansion, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.72)
                        .contentTransition(.numericText(countsDown: false))
                        .animation(SpringMotion.standard, value: elapsed)
                }
            }
            .foregroundStyle(model.isRecordingPaused ? EditorTheme.secondaryText : EditorTheme.primaryText)
            .frame(width: 70 + 20 * expansion, height: 30 + 6 * expansion)
            .contentShape(Rectangle())
        }
        .buttonStyle(RecorderPlainPressButtonStyle())
        .accessibilityLabel(appLocalized(name))
        .accessibilityHint(hint)
        .accessibilityIdentifier("recorder.recording.clock")
        .help(hasWarning ? appLocalized(name) : hint)
    }

    @ViewBuilder private var signal: some View {
        if let warning = model.microphoneInterruption {
            RecorderGlyph(.mic, muted: true).foregroundStyle(EditorTheme.destructiveText)
                .help(warning).accessibilityHidden(false).accessibilityLabel(warning)
        } else if model.configuration.recordsMicrophone {
            RecorderLevelBars(meter: model.microphoneInputLevel, active: !model.isRecordingPaused)
                .help(appLocalized("麦克风实时音量"))
        } else {
            RecorderGlyph(.mic, 14, muted: true).foregroundStyle(EditorTheme.tertiaryText)
                .help(appLocalized("麦克风已关闭"))
        }
    }

    @ViewBuilder private var recordingQualityWarning: some View {
        if let warning = qualityWarningMonitor.warning {
            RecorderPopoverButton(id: "recording-quality", title: warning.title, width: RecorderIslandLayout.warningWidth, height: 28) {
                EditorSymbol("exclamationmark.triangle.fill", size: 12).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(EditorTheme.destructiveText)
            } panel: {
                RecorderActionList(title: warning.title, items: [
                    .info(warning.recentDroppedFramesText), .info(warning.recentWriteHealthText),
                    .info(warning.droppedFramesText), .separator,
                    .info("可变帧率的正常降帧不会触发此提示"), .info("这是画面写入提示，与录音无关")
                ])
            }.help(warning.helpText)
        }
    }

    private func pauseButton(side: CGFloat) -> some View {
        return RecorderNativeActionButton(
            accessibilityLabel: appLocalized(model.isRecordingPaused ? "继续录制" : "暂停录制"),
            accessibilityIdentifier: RecorderAccessibilityID.recordingPauseResume,
            isEnabled: !model.isPauseTransitioning, width: side, height: side, action: model.toggleRecordingPause
        ) {
            RecorderGlyph(model.isRecordingPaused ? .play : .pause, 14)
                .foregroundStyle(EditorTheme.primaryText).id(model.isRecordingPaused)
                .transition(.scale(scale: 0.86).combined(with: .opacity))
                .animation(RecorderMotion.quick, value: model.isRecordingPaused)
        }
    }

    private func stopButton(side: CGFloat) -> some View {
        return RecorderNativeActionButton(accessibilityLabel: appLocalized("结束录制"),
            accessibilityIdentifier: RecorderAccessibilityID.recordingStop,
            width: side, height: side, cornerRadius: side * 0.28, highlightOpacity: 0, action: model.stopRecording) {
            RecorderTakeKey(stopping: true).scaleEffect(side / 36)
        }
    }

    private var recordingMenuItems: [RecorderMenuItem] {
        let canHideDesktopElements = model.configuration.source != .window
            && model.configuration.source != .device

        var items: [RecorderMenuItem] = [
            .action("添加录制标记", systemImage: "bookmark", detail: model.recordingMarkerShortcutAvailable ? "⌃⌥M" : nil,
                    isEnabled: model.canAddRecordingMarker, handler: model.addRecordingMarker),
            .separator
        ]
        if canHideDesktopElements {
            items.append(
                .action(
                    "录制画面中隐藏桌面文件",
                    isOn: model.configuration.hidesDesktopFiles
                ) {
                    model.setHidesDesktopFiles(!model.configuration.hidesDesktopFiles)
                }
            )
            items.append(
                .action(
                    "录制画面中隐藏 Dock",
                    isOn: model.configuration.hidesDock
                ) {
                    model.setHidesDock(!model.configuration.hidesDock)
                }
            )
            items.append(.separator)
        }

        items.append(
            .action(RecordingTakeAction.restart.title, isEnabled: !model.isPauseTransitioning) {
                pendingAction = RecordingTakeAction.restart.confirmation(for: model)
            }
        )
        items.append(
            .action(RecordingTakeAction.discard.title, isEnabled: !model.isPauseTransitioning) {
                pendingAction = RecordingTakeAction.discard.confirmation(for: model)
            }
        )
        return items
    }

    private func elapsedText(at date: Date) -> String {
        let seconds = max(Int(model.elapsedRecordingTime(at: date)), 0)
        // Past an hour, "75:03" stops reading as a duration.
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

enum RecordingTakeAction {
    case restart, discard

    var title: String { self == .restart ? "重新录制…" : "丢弃这次录制…" }
    var symbol: String { self == .restart ? "arrow.counterclockwise" : "trash" }

    @MainActor func confirmation(for model: AppModel) -> AppDialog? {
        guard model.phase == .recording, !model.isPauseTransitioning,
              let runID = model.recordingRuns.active?.id else { return nil }
        return AppDialog(
            title: self == .restart ? "停止当前录制并重新开始？" : "将这次录制移到废纸篓？",
            message: self == .restart
                ? "当前录制将移到废纸篓，随后使用相同设置重新开始。"
                : "当前录制和相关素材将移到废纸篓，随后返回录制准备。",
            symbol: symbol,
            actions: [
                .init(id: "cancel", title: "取消", role: .cancel),
                .init(id: "confirm", title: self == .restart ? "重新录制" : "移到废纸篓", role: .destructive) { _ in
                    guard model.recordingRuns.isCurrent(runID) else { return }
                    if self == .restart { model.restartCurrentRecording() }
                    else { model.discardCurrentRecording() }
                }
            ])
    }
}

/// The open curve echoes the right edge of the DogSC mark. The live stop
/// key is deliberately symmetric and uses a square to distinguish the action.
struct RecorderTakePlate: Shape {
    let ready: Bool
    func path(in rect: CGRect) -> Path {
        let leading = rect.height * 0.28
        let trailing = ready ? rect.height * 0.49 : leading
        return UnevenRoundedRectangle(topLeadingRadius: leading, bottomLeadingRadius: leading,
            bottomTrailingRadius: trailing, topTrailingRadius: trailing, style: .continuous).path(in: rect)
    }
}

struct RecorderTakeKey: View {
    let stopping: Bool
    var preview = false
    @State private var hovered = false
    var body: some View {
        let side: CGFloat = stopping ? 36 : 38
        ZStack {
            RecorderTakePlate(ready: !stopping).fill(EditorTheme.recording)
            if stopping {
                RoundedRectangle(cornerRadius: 2.7, style: .continuous)
                    .fill(EditorTheme.onAccentFill).frame(width: 12, height: 12)
            } else if preview {
                AppLineIcon(kind: .arrowRight, size: 18)
                    .foregroundStyle(EditorTheme.onAccentFill)
            } else {
                Circle().strokeBorder(EditorTheme.onAccentFill, lineWidth: 1.55).frame(width: 19, height: 19)
                Circle().fill(EditorTheme.onAccentFill).frame(width: 10, height: 10)
            }
        }
        .frame(width: side, height: side)
        .animation(RecorderMotion.fade, value: preview)
        .brightness(hovered ? 0.05 : 0)
        .animation(RecorderMotion.quick, value: hovered)
        .onHover { hovered = $0 }
    }
}

struct RecorderTakeIndicator: View {
    enum Phase { case preparing, live, paused, finishing }
    let state: Phase
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let tint = state == .paused ? EditorTheme.bodyText : EditorTheme.recording
        ZStack {
            Circle().fill(tint.opacity(0.13))
            if state == .live && !reduced {
                RecorderStartPulse(tint: tint)
            }
            if state == .preparing || state == .finishing {
                ActivityRing(20, tint: tint)
            }
            if state == .paused {
                HStack(spacing: 2) {
                    Capsule().fill(tint).frame(width: 2.5, height: 9)
                    Capsule().fill(tint).frame(width: 2.5, height: 9)
                }
                .transition(.opacity)
            } else {
                RoundedRectangle(cornerRadius: state == .finishing ? 1.5 : 4, style: .continuous)
                    .fill(tint).frame(width: 8, height: 8)
            }
        }
        .frame(width: 18, height: 18)
        .animation(reduced ? nil : RecorderMotion.settle, value: state)
        .accessibilityHidden(true)
    }
}

/// One beat on start and resume. Once landed there is no live animation
/// competing with the recorder or the input meter.
private struct RecorderStartPulse: View {
    let tint: Color
    @State private var landed = false
    var body: some View {
        Circle().stroke(tint.opacity(landed ? 0 : 0.65), lineWidth: 1.5)
            .scaleEffect(landed ? 1.32 : 0.5)
            .onAppear { withAnimation(.easeOut(duration: 0.42)) { landed = true } }
            .allowsHitTesting(false)
    }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case frame = "画面"
    case opening = "开场"
    case zoom = "运镜"
    case cursor = "光标"
    case camera = "摄像头"
    case audio = "声音"

    var id: String { rawValue }
    var localizedLabel: String { appLocalized(rawValue) }

}

/// The frame inspector contains several different authoring tasks. Keeping
/// them as a second, horizontal level prevents a long wallpaper browser from
/// burying high-frequency layout and appearance controls.
enum FrameInspectorTab: String, CaseIterable, Identifiable {
    case background = "背景"
    case layout = "布局"
    case mockup = "样机"

    var id: String { rawValue }
    var localizedLabel: String { appLocalized(rawValue) }

    var icon: String {
        switch self {
        case .background: "square.3.layers.3d"
        case .layout: "rectangle.inset.filled"
        case .mockup: "macwindow"
        }
    }
}

enum BackgroundPanelTab: String, CaseIterable, Identifiable {
    case wallpaper = "壁纸"
    case pattern = "网格"
    case dynamic = "动效"
    case image = "自定"

    var id: String { rawValue }
    var localizedLabel: String { appLocalized(rawValue) }

    var icon: String {
        switch self {
        case .wallpaper: return "photo"
        case .pattern: return "grid"
        case .dynamic: return "waveform.path.ecg.rectangle"
        case .image: return "photo.badge.plus"
        }
    }
}

enum CropEdge {
    case left
    case right
    case top
    case bottom
}

enum CropHandle: CaseIterable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
}
