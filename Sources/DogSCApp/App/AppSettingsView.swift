import AppKit
import AVFoundation
import CoreGraphics
import RecorderCore
import SwiftUI

enum AppSettingsSection: String, CaseIterable, Identifiable {
    case general
    case editor
    case recording
    case ai
    case shortcuts
    case permissions
    case about

    var id: Self { self }

    var label: String {
        switch self {
        case .general: appLocalized("通用")
        case .editor: appLocalized("编辑与导出")
        case .recording: appLocalized("录制")
        case .ai: "AI"
        case .shortcuts: appLocalized("快捷键")
        case .permissions: appLocalized("权限")
        case .about: String(format: appLocalized("关于 %@"), AppIdentity.displayName)
        }
    }

    var icon: AppLineIcon.Kind {
        switch self {
        case .general: .settings
        case .editor: .editorLayout
        case .recording: .record
        case .ai: .sparkle
        case .shortcuts: .keyboard
        case .permissions: .shield
        case .about: .info
        }
    }
}

@MainActor
final class AppSettingsNavigation: ObservableObject {
    private(set) var entryEdge = Edge.bottom
    @Published var selectedSection = AppSettingsSection.general {
        didSet {
            guard oldValue != selectedSection else { return }
            entryEdge = editorSwapEdge(from: oldValue, to: selectedSection, in: AppSettingsSection.allCases, vertical: true)
        }
    }
}

/// The settings window: categories on the left, one setting per row on the
/// right, the same controls as the editor.
struct AppSettingsView: View {
    @ObservedObject private var languageSettings = AppLanguageSettings.shared
    @ObservedObject private var updateController = AppUpdateController.shared
    @ObservedObject var navigation = AppSettingsNavigation()

    @AppStorage(AppPreferences.exportCompletionSoundEnabledKey)
    private var exportCompletionSoundEnabled = true
    @AppStorage(AppPreferences.audioLoudnessNormalizationEnabledKey)
    private var audioLoudnessNormalizationEnabled = true
    @AppStorage(AppPreferences.previewResolutionModeKey)
    private var previewResolutionMode = EditorPreviewResolutionMode.defaultValue
    @AppStorage(AppPreferences.editorTimelineSnappingEnabledKey)
    private var timelineSnappingEnabled = false
    @AppStorage(AppPreferences.exportDefaultResolutionKey)
    private var exportDefaultResolution = CanvasResolution.source
    @AppStorage(AppPreferences.recordingCameraPreviewShapeKey)
    private var recordingCameraPreviewShape = RecordingCameraPreviewShape.circle
    @AppStorage(AppPreferences.recordingCameraPreviewVisibleKey)
    private var recordingCameraPreviewVisible = true
    @AppStorage(AppPreferences.recordingFrameRateKey)
    private var recordingFrameRate = OutputFrameRate.fps60.rawValue
    @AppStorage(AppPreferences.recordingHidesDesktopIconsKey)
    private var recordingHidesDesktopIcons = false
    @State private var scrollPositions = AppScrollPositionMemory<AppSettingsSection>()
    @AppStorage(RecorderCountdown.openEditor) private var opensEditorAfterTake = false
    @AppStorage(AppPreferences.recordingHidesDockKey)
    private var recordingHidesDock = false
    @AppStorage(AppPreferences.appearancePreferenceKey)
    private var appearancePreference = AppAppearancePreference.dark
    @AppStorage(CaptureDevicePreferenceKey.systemAudioEnabled)
    private var recordsSystemAudioByDefault = true
    @AppStorage(CaptureDevicePreferenceKey.microphoneEnabled)
    private var recordsMicrophoneByDefault = false
    @AppStorage(CaptureDevicePreferenceKey.microphoneName)
    private var preferredMicrophoneName = ""

    @State private var didResetWindowState = false
    @State private var isPlayingSoundPreview = false
    @State private var microphones: [CaptureDeviceInfo] = []
    @State private var projectsFolder = ProjectStore.savedProjectsFolder
    @State private var libraryFolder = AssetLibrary.shared.folder
    @State private var exportFolder = AppPreferences.exportDirectoryURL
    @State private var fileLocationError: String?
    @State private var privacyLaunchFailed = false

    @State private var hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibilityPermission = AXIsProcessTrusted()
    @State private var cameraPermission = CapturePermissionState(
        authorizationStatus: AVCaptureDevice.authorizationStatus(for: .video)
    )
    @State private var microphonePermission = CapturePermissionState(
        authorizationStatus: AVCaptureDevice.authorizationStatus(for: .audio)
    )

    private var requiredPermissionsReady: Bool {
        hasScreenRecordingPermission && hasAccessibilityPermission
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 800
            HStack(spacing: 0) {
                sidebar
                    .frame(width: compact ? 182 : 192)
                    .background(EditorTheme.backgroundDeep)
                Rectangle().fill(EditorTheme.chrome(0.075)).frame(width: 1)
                let section = navigation.selectedSection
                AppPageSwap(id: section, from: navigation.entryEdge) {
                    AppKeyboardFocusScrollView(savedPosition: scrollPositions.position(for: section)) {
                        VStack(alignment: .leading, spacing: 0) {
                            pageContent(for: section)
                        }
                        .frame(maxWidth: 710, alignment: .leading)
                        .padding(.horizontal, compact ? 20 : 34)
                        .padding(.vertical, 32)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.automatic)
                }
            }
        }
        .frame(idealWidth: AppSettingsWindowController.preferredSize.width,
               idealHeight: AppSettingsWindowController.preferredSize.height)
        .background(EditorTheme.panelSurface)
        .ignoresSafeArea(.container, edges: .top)
        .appControlFocusAppearance()
        .onChange(of: appearancePreference) { _, _ in
            AppPreferences.applyAppearancePreferenceToOpenWindows()
        }
        .onChange(of: recordingHidesDesktopIcons) { _, _ in WindowCoordinator.refreshRecordingSurfaceDefaults() }
        .onChange(of: recordingHidesDock) { _, _ in WindowCoordinator.refreshRecordingSurfaceDefaults() }
        .onChange(of: recordingCameraPreviewVisible) { _, _ in
            NotificationCenter.default.post(name: .recordingCameraPreviewVisibilityDidChange, object: nil)
        }
        .onChange(of: recordingCameraPreviewShape) { _, _ in
            NotificationCenter.default.post(
                name: .recordingCameraPreviewShapeDidChange,
                object: nil
            )
        }
        .onChange(of: recordsSystemAudioByDefault) { _, enabled in
            WindowCoordinator.setDefaultSystemAudioRecordingEnabled(enabled)
        }
        .onChange(of: recordsMicrophoneByDefault) { _, enabled in
            WindowCoordinator.setDefaultMicrophoneRecordingEnabled(enabled)
        }
        .onAppear {
            languageSettings.refreshFromPreferences()
            refreshPermissionStates()
            updateController.startIfEligible()
        }
        .onChange(of: navigation.selectedSection) { _, section in
            if section == .permissions { refreshPermissionStates() }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            languageSettings.refreshFromPreferences()
            refreshPermissionStates()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                DogMark(size: 26)
                    .accessibilityHidden(true)
                Text(appLocalized("设置"))
                    .font(.appUI(size: 17, weight: .semibold))
                    .foregroundStyle(EditorTheme.primaryText)
            }
            .padding(.leading, 11)
            .padding(.top, 42)
            .padding(.bottom, 14)
            ForEach(AppSettingsSection.allCases.filter { $0 != .about }) { section in
                sidebarItem(section)
            }
            Spacer(minLength: 0)
            sidebarItem(.about)
        }
        .appSelectionIndicator(navigation.selectedSection) {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(EditorTheme.selectionWash)
                .overlay(alignment: .leading) {
                    Capsule().fill(EditorTheme.accent).frame(width: 2.5, height: 18).offset(x: -9)
                }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func sidebarItem(_ section: AppSettingsSection) -> some View {
        SettingsSidebarRow(
            section: section,
            selected: navigation.selectedSection == section,
            showsAlertDot: section == .permissions && !requiredPermissionsReady
        ) {
            if navigation.selectedSection != section {
                navigation.selectedSection = section
            }
        }
    }

    // MARK: - Pages

    @ViewBuilder
    private func pageContent(for section: AppSettingsSection) -> some View {
        switch section {
        case .general: generalPage
        case .editor: editorPage
        case .recording: recordingPage
        case .ai: AppSettingsAIPage()
        case .shortcuts: AppSettingsShortcutsPage()
        case .permissions: permissionsPage
        case .about: AppAboutSettingsView()
        }
    }

    @ViewBuilder
    private var generalPage: some View {
        SettingsPageHeader(title: "通用", lead: "语言、外观和文件位置")
        SettingsGroup {
            SettingsRow("语言") { SettingsLanguageMenu() }
            SettingsRow("外观", last: true) {
                AppearanceChoices(preference: $appearancePreference)
            }
        }
        SettingsGroup("文件", icon: .folder) {
            SettingsRow("项目保存在", detail: "新录制自动存到这里") {
                SettingsPathControl(url: projectsFolder, action: chooseProjectsFolder)
            }
            SettingsRow("素材库", detail: "跨项目使用的收藏素材", last: true) {
                SettingsPathControl(url: libraryFolder, action: chooseLibraryFolder)
            }
        }
        fileLocationErrorText
    }

    @ViewBuilder
    private var editorPage: some View {
        SettingsPageHeader(title: "编辑与导出", lead: "编辑器的默认行为和导出位置")
        SettingsGroup("编辑", icon: .scissors) {
            SettingsRow("默认预览画质", detail: "编辑器里也可以随时切换") {
                AppSegmentedChoice(options: [.low, .full], selection: $previewResolutionMode,
                                   label: { $0.label }, optionMinWidth: 64)
            }
            SettingsRow("时间线吸附", detail: "拖动时吸附到播放头和片段边缘") {
                EditorToggle(isOn: $timelineSnappingEnabled)
                    .accessibilityLabel(appLocalized("时间线吸附"))
            }
            SettingsRow("编辑窗口布局", detail: didResetWindowState ? "已恢复默认大小与位置" : "恢复默认大小和面板宽度", last: true) {
                Button(appLocalized("恢复")) {
                    AppPreferences.resetRememberedEditorWindowState()
                    didResetWindowState = true
                }
                .buttonStyle(.appSheet)
                .disabled(didResetWindowState)
            }
        }
        SettingsGroup("导出", icon: .export) {
            SettingsRow("导出到") {
                SettingsPathControl(url: exportFolder, action: chooseExportFolder)
            }
            SettingsRow("默认分辨率", detail: "用于新录制的项目") {
                SettingsMenu(resolutionTitle(exportDefaultResolution)) {
                    ForEach(CanvasResolution.allCases) { resolution in
                        Button(resolutionTitle(resolution)) { exportDefaultResolution = resolution }
                    }
                }
                .accessibilityLabel(appLocalized("默认分辨率"))
            }
            SettingsRow("声音响度自适应", detail: "自动提升偏轻的录音并保护混音峰值，剪辑试听与导出一致") {
                EditorToggle(isOn: $audioLoudnessNormalizationEnabled)
                    .accessibilityLabel(appLocalized("声音响度自适应"))
            }
            SettingsRow("导出完成时播放提示音", last: true) {
                Button(action: playSampleSound) {
                    HStack(spacing: 6) {
                        AppLineIcon(kind: .play, size: 12)
                        Text(appLocalized(isPlayingSoundPreview ? "播放中" : "试听"))
                    }
                }
                .buttonStyle(.appSheetGhost)
                .disabled(!exportCompletionSoundEnabled)
                EditorToggle(isOn: $exportCompletionSoundEnabled)
                    .accessibilityLabel(appLocalized("导出完成提示音"))
            }
        }
        ExportCacheSettings()
        fileLocationErrorText
    }

    private func resolutionTitle(_ resolution: CanvasResolution) -> String {
        resolution == .source ? appLocalized("原始") : resolution.rawValue
    }

    @ViewBuilder
    private var recordingPage: some View {
        SettingsPageHeader(title: "录制", lead: "下次开始录制时使用这些设置")
        SettingsGroup("声音与镜头", icon: .waveform) {
            SettingsRow("录制系统声音", detail: "电脑播放的声音") {
                EditorToggle(isOn: $recordsSystemAudioByDefault)
                    .accessibilityLabel(appLocalized("录制系统声音"))
            }
            SettingsRow("录制麦克风") {
                SettingsMenu(preferredMicrophoneName.isEmpty ? appLocalized("默认麦克风") : preferredMicrophoneName) {
                    if microphones.isEmpty {
                        Text(appLocalized("没有可用的麦克风"))
                    }
                    ForEach(microphones) { device in
                        Button(device.name) { chooseMicrophone(device) }
                    }
                }
                .accessibilityLabel(appLocalized("麦克风"))
                EditorToggle(isOn: $recordsMicrophoneByDefault)
                    .accessibilityLabel(appLocalized("录制麦克风"))
            }
            SettingsRow("摄像头悬浮窗", detail: "录制时在屏幕上显示自己", last: true) {
                SettingsMenu(recordingCameraPreviewShape.label) {
                    ForEach(RecordingCameraPreviewShape.allCases) { shape in
                        Button(shape.label) { recordingCameraPreviewShape = shape }
                    }
                }
                .disabled(!recordingCameraPreviewVisible)
                .accessibilityLabel(appLocalized("悬浮窗形状"))
                EditorToggle(isOn: $recordingCameraPreviewVisible)
                    .accessibilityLabel(appLocalized("摄像头悬浮窗"))
            }
        }
        SettingsGroup("录制选项", icon: .record) {
            SettingsRow("录制帧率", detail: "30 帧节省空间，60 帧适合快速运动") {
                AppSegmentedChoice(options: [OutputFrameRate.fps30.rawValue, OutputFrameRate.fps60.rawValue],
                                   selection: $recordingFrameRate, label: { "\($0)" }, optionMinWidth: 64)
            }
            SettingsRow("倒计时") { CountdownChoice() }
            SettingsRow("录完直接进入剪辑台", last: true) {
                EditorToggle(isOn: $opensEditorAfterTake)
                    .accessibilityLabel(appLocalized("录完直接进入剪辑台"))
            }
        }
        SettingsGroup("桌面与指针", icon: .display) {
            SettingsRow("显示鼠标与点击", detail: "仍保留指针轨迹，可在剪辑台更改显示方式。") {
                RecordingPointerChoice()
            }
            SettingsRow("隐藏桌面图标", detail: "录制时自动隐藏") {
                EditorToggle(isOn: $recordingHidesDesktopIcons)
                    .accessibilityLabel(appLocalized("隐藏桌面图标"))
            }
            SettingsRow("隐藏程序坞", last: true) {
                EditorToggle(isOn: $recordingHidesDock)
                    .accessibilityLabel(appLocalized("隐藏程序坞"))
            }
        }
        .task {
            let snapshot = await CaptureDeviceCatalog.snapshotForUI()
            if !Task.isCancelled { microphones = snapshot.microphones }
        }
    }

    @ViewBuilder
    private var permissionsPage: some View {
        SettingsPageHeader(title: "权限", lead: "录屏需要两项权限，其余按需开启")
        let items = permissionItems
        ForEach([true, false], id: \.self) { required in
            let rows = items.filter { $0.required == required }
            SettingsGroup(required ? "必需" : "可选", icon: required ? .shield : .sliders) {
                ForEach(rows) { item in
                    SettingsPermissionRow(item: item, last: item.id == rows.last?.id) {
                        privacyLaunchFailed = !AppSettingsWindowController.shared.openPrivacySettings(item.pane)
                    }
                }
            }
        }
        if privacyLaunchFailed {
            Text(appLocalized("未能打开系统设置。请前往「隐私与安全性」手动开启权限。"))
                .font(.appUI(size: 12.5))
                .foregroundStyle(EditorTheme.destructiveText)
        }
    }

    @ViewBuilder
    private var fileLocationErrorText: some View {
        if let fileLocationError {
            Text(fileLocationError)
                .font(.appUI(size: 12.5))
                .foregroundStyle(EditorTheme.destructiveText)
                .padding(.top, 10)
        }
    }

    private var permissionItems: [SettingsPermissionItem] {
        [
            SettingsPermissionItem(title: "屏幕录制", detail: "录下屏幕画面", icon: .display, required: true,
                                   status: hasScreenRecordingPermission ? .granted : .missing,
                                   pane: "Privacy_ScreenCapture"),
            SettingsPermissionItem(title: "辅助功能", detail: "记录鼠标点击，用来自动缩放", icon: .cursor, required: true,
                                   status: hasAccessibilityPermission ? .granted : .missing,
                                   pane: "Privacy_Accessibility"),
            SettingsPermissionItem(title: "摄像头", detail: "录制时拍摄自己", icon: .lens, required: false,
                                   status: status(for: cameraPermission), pane: "Privacy_Camera"),
            SettingsPermissionItem(title: "麦克风", detail: "录下你的声音", icon: .microphone, required: false,
                                   status: status(for: microphonePermission), pane: "Privacy_Microphone"),
        ]
    }

    /// Remembers the chosen microphone and turns it on for new recordings.
    private func chooseMicrophone(_ device: CaptureDeviceInfo) {
        let defaults = UserDefaults.standard
        defaults.set(device.id, forKey: CaptureDevicePreferenceKey.microphoneID)
        defaults.set(device.name, forKey: CaptureDevicePreferenceKey.microphoneName)
        preferredMicrophoneName = device.name
        if recordsMicrophoneByDefault {
            WindowCoordinator.setDefaultMicrophoneRecordingEnabled(true)
        } else {
            recordsMicrophoneByDefault = true
        }
    }

    private func status(for state: CapturePermissionState) -> SettingsPermissionStatus {
        switch state {
        case .authorized: .granted
        case .notDetermined: .askLater
        case .denied, .restricted: .missing
        }
    }

    // MARK: - 操作方法

    private func playSampleSound() {
        isPlayingSoundPreview = true
        NSSound(named: NSSound.Name("Glass"))?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            isPlayingSoundPreview = false
        }
    }

    private func refreshPermissionStates() {
        withAnimation(RecorderMotion.settle) {
            hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
            hasAccessibilityPermission = AXIsProcessTrusted()
            cameraPermission = CapturePermissionState(
                authorizationStatus: AVCaptureDevice.authorizationStatus(for: .video)
            )
            microphonePermission = CapturePermissionState(
                authorizationStatus: AVCaptureDevice.authorizationStatus(for: .audio)
            )
        }
    }

    private func chooseProjectsFolder() {
        Task { @MainActor in
            guard let url = await chooseDirectory(title: "选择项目自动保存位置", initialURL: projectsFolder) else { return }
            do {
                try ProjectStore.setSavedProjectsFolder(url)
                projectsFolder = ProjectStore.savedProjectsFolder
                fileLocationError = nil
            } catch {
                fileLocationError = String(format: appLocalized("无法设置项目位置：%@"), error.localizedDescription)
            }
        }
    }

    private func chooseLibraryFolder() {
        Task { @MainActor in
            guard let url = await chooseDirectory(title: "选择素材库位置", initialURL: libraryFolder) else { return }
            AssetLibrary.shared.setFolder(url)
            libraryFolder = AssetLibrary.shared.folder
        }
    }

    private func chooseExportFolder() {
        Task { @MainActor in
            guard let url = await chooseDirectory(title: "选择成片导出位置", initialURL: exportFolder) else { return }
            do {
                try AppPreferences.setExportDirectory(url)
                exportFolder = AppPreferences.exportDirectoryURL
                fileLocationError = nil
            } catch {
                fileLocationError = String(format: appLocalized("无法设置导出位置：%@"), error.localizedDescription)
            }
        }
    }

    private func chooseDirectory(title: String, initialURL: URL) async -> URL? {
        await AppFilePanel.open { panel in
            panel.title = appLocalized(title)
            panel.prompt = appLocalized("选择")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = initialURL
        }?.first
    }
}

/// Isolated sidebar item so hover transitions never rebuild the active Settings page.
private struct SettingsSidebarRow: View {
    let section: AppSettingsSection
    let selected: Bool
    let showsAlertDot: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let hovered = isHovered && !selected
        let shape = RoundedRectangle(cornerRadius: EditorInterfaceRadius.row, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                AppLineIcon(kind: section.icon, size: 17)
                    .frame(width: 18, height: 18)
                Text(section.label)
                    .font(.appUI(size: 13.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.92)
                Spacer(minLength: 0)
                if showsAlertDot {
                    Circle().fill(EditorTheme.accent).frame(width: 5, height: 5)
                        .accessibilityLabel(appLocalized("有权限未开启"))
                }
            }
            .foregroundStyle(selected ? EditorTheme.focus : (hovered ? EditorTheme.primaryText : EditorTheme.bodyText))
            .padding(.horizontal, 11)
            .frame(height: 40)
            .background {
                shape.fill(EditorTheme.chrome(hovered ? EditorStateWash.hover : 0))
                    .animation(SpringMotion.micro, value: hovered)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .appSelectionAnchor(selected)
        .animation(SpringMotion.fade, value: selected)
        .appButtonKeyboardFocus(in: shape)
        .onHover { isHovered = $0 }
        .accessibilityLabel(section.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.section.\(section.rawValue)")
    }
}

/// Miniature working surfaces use the editor inks. The split sample belongs
/// to Follow System and stays distinct regardless of the current scheme.
private struct AppearanceChoices: View {
    @Binding var preference: AppAppearancePreference

    var body: some View {
        HStack(spacing: 8) {
            ForEach(AppAppearancePreference.allCases) { option in
                let selected = preference == option
                Button { preference = option } label: {
                    VStack(spacing: 6) {
                        ZStack {
                            illustration.environment(\.colorScheme, option == .dark ? .dark : .light)
                            if option == .system {
                                illustration.environment(\.colorScheme, .dark)
                                    .mask(alignment: .trailing) { Rectangle().frame(width: 37) }
                            }
                        }
                        .frame(width: 74, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(EditorTheme.hairline, lineWidth: 1)
                        }
                        .appSelectionAnchor(selected)
                        Text(option.label)
                            .lineLimit(1)
                            .font(.appUI(size: 12, weight: .medium))
                            .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
                    }
                    .padding(4)
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .appSelectionIndicator(preference) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .inset(by: -3)
                .stroke(EditorTheme.accent, lineWidth: 2)
        }
    }

    private var illustration: some View {
        VStack(spacing: 3) {
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(EditorTheme.chrome(0.28)).frame(width: 3, height: 3)
                }
                Spacer()
                Capsule().fill(EditorTheme.accent).frame(width: 12, height: 4)
            }
            HStack(spacing: 4) {
                VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { index in
                        Capsule().fill(index == 0 ? EditorTheme.accent : EditorTheme.chrome(0.16))
                            .frame(width: 12, height: 3)
                    }
                    Spacer(minLength: 0)
                }
                RoundedRectangle(cornerRadius: 3).fill(EditorTheme.chrome(0.1))
                RoundedRectangle(cornerRadius: 2).fill(EditorTheme.chrome(0.08)).frame(width: 12)
            }
            Capsule().fill(EditorTheme.chrome(0.15)).frame(height: 4)
        }
        .padding(5)
        .background(EditorTheme.panelSurface)
        .accessibilityHidden(true)
    }
}
