import AVFoundation
import SwiftUI

/// A local override survives toolbar replacement during a take. It must
/// never change the device chosen for the next screen recording.
enum VoiceoverMicrophone: Hashable {
    case recorder, system, device(String)

    func resolved(in inputs: [CaptureDeviceInfo], recorderID: String?) -> CaptureDeviceInfo? {
        switch self {
        case .system: return nil
        case .recorder: return inputs.first { $0.id == recorderID }
        case let .device(id):
            return inputs.first { $0.id == id } ?? inputs.first { $0.id == recorderID }
        }
    }
}

struct EditorVoiceoverButton: View {
    let player: EditorPlaybackController
    let store: EditorStore
    let clock: EditorPlaybackRestingClock
    let onError: (String) -> Void
    let onInserted: () -> Void
    @State private var isPresented = false
    var body: some View {
        Button(action: present) {
            AppLineIcon(kind: .microphone, size: 17)
                .foregroundStyle(isPresented ? EditorTheme.focus : EditorTheme.bodyText)
                .frame(width: 29, height: 29).contentShape(Rectangle())
        }
        .buttonStyle(EditorTimelineControlButtonStyle())
        .disabled(!player.canPlay || !player.isPreviewActive)
        .accessibilityLabel(appLocalized("录制旁白"))
        .accessibilityIdentifier("editor.timeline.voiceover")
        .help(appLocalized("从播放头录制旁白"))
        .editorPopoverKeyboardEntry(action: present)
        .editorPopover(isPresented: $isPresented, arrowEdge: .top) {
            EditorVoiceoverSetup(time: clock.time, duration: player.duration,
                                 microphone: Bindable(player.voiceover).microphone,
                                 cancel: { isPresented = false }) { deviceID in
                isPresented = false
                player.voiceover.begin(player: player, store: store, deviceID: deviceID,
                                       onError: onError, onInserted: onInserted)
            }
        }
    }

    private func present() {
        EditorAssetMonitor.shared.returnToProgramme()
        MediaAudition.shared.stop()
        player.endHoverPreview()
        player.pause()
        isPresented = true
    }
}

struct EditorVoiceoverSetup: View {
    let time: TimeInterval
    let duration: TimeInterval
    @Binding var microphone: VoiceoverMicrophone
    let cancel: () -> Void
    let start: (String?) -> Void
    @State private var inputs: [CaptureDeviceInfo]?
    @State private var hovering = false
    @AppStorage(CaptureDevicePreferenceKey.microphoneID) private var recorderID: String?
    @State private var catalogRevision = 0

    var body: some View {
        let hasRoom = duration - time >= 0.25
        let selected = microphone.resolved(in: inputs ?? [], recorderID: recorderID)
        let title = inputs == nil ? appLocalized("正在准备麦克风…")
            : inputs?.isEmpty == true ? appLocalized("没有可用的麦克风")
            : selected?.name ?? appLocalized("系统默认")
        let inputHelp = microphone == .recorder ? appLocalized("跟随录制条") + " · " + title : title
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                AppLineIcon(kind: .microphone, size: 16).foregroundStyle(EditorTheme.focus)
                Text(appLocalized("录制旁白")).font(.appUI(size: 14, weight: .semibold))
                Spacer()
                Text(verbatim: MotionInspectorLogic.timecode(time))
                    .font(.appUI(size: 12, design: .monospaced)).foregroundStyle(EditorTheme.secondaryText)
            }
            HStack(spacing: 14) {
                Text(appLocalized("麦克风")).font(.appUI(size: 13))
                Menu {
                    Picker(appLocalized("麦克风"), selection: $microphone) {
                        let bar = VoiceoverMicrophone.recorder.resolved(in: inputs ?? [], recorderID: recorderID)
                        Text(verbatim: appLocalized("跟随录制条") + " · " + (bar?.name ?? appLocalized("系统默认")))
                            .tag(VoiceoverMicrophone.recorder)
                        Divider()
                        Text(appLocalized("系统默认")).tag(VoiceoverMicrophone.system)
                        ForEach(inputs ?? []) { input in
                            Text(verbatim: input.name).tag(VoiceoverMicrophone.device(input.id))
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        AppLineIcon(kind: .chevronDown, size: 11).foregroundStyle(EditorTheme.secondaryText)
                    }
                    .font(.appUI(size: 13))
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(EditorTheme.chrome(hovering ? 0.09 : 0.05),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .disabled(inputs?.isEmpty != false)
                .help(inputHelp)
                .onHover { hovering = $0 }
                .accessibilityLabel(appLocalized("麦克风"))
                .accessibilityValue(inputHelp)
                .accessibilityIdentifier("editor.timeline.voiceover.input")
            }
            Text(hasRoom ? appLocalized("画面静音播放，旁白录至独立音轨。")
                         : VoiceoverError.unavailable.localizedDescription)
                .font(EditorTypography.helper).foregroundStyle(EditorTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button(appLocalized("取消"), action: cancel)
                    .buttonStyle(.editorGhost).keyboardShortcut(.cancelAction)
                Button {
                    start(selected?.id)
                } label: {
                    HStack(spacing: 6) {
                        Circle().frame(width: 8, height: 8)
                        Text(appLocalized("开始录音"))
                    }
                }
                .buttonStyle(.editorPrimary(minHeight: 30))
                .disabled(!hasRoom || inputs?.isEmpty != false)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("editor.timeline.voiceover.start")
            }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .padding(16).frame(width: 300)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .receive(on: RunLoop.main)) { _ in catalogRevision &+= 1 }
        .task(id: catalogRevision) {
            let available = await CaptureDeviceCatalog.microphoneChoices()
            guard !Task.isCancelled else { return }
            if case let .device(id) = microphone, !available.contains(where: { $0.id == id }) {
                microphone = .recorder
            }
            inputs = available
        }
    }
}

struct EditorVoiceoverStatus: View {
    let session: EditorVoiceover

    var body: some View {
        HStack(spacing: 12) {
            if session.phase == .recording {
                Circle().fill(EditorTheme.destructiveText).frame(width: 9, height: 9)
                Text(appLocalized(session.missingSignal ? "未检测到声音" : "正在录制旁白"))
                    .foregroundStyle(session.missingSignal ? EditorTheme.destructiveText : EditorTheme.primaryText)
                    .font(.appUI(size: 12.5, weight: .semibold))
                Text(verbatim: MotionInspectorLogic.timecode(session.elapsed))
                    .font(.appUI(size: 12, design: .monospaced))
                Rectangle().fill(EditorTheme.hairline).frame(width: 1, height: 16)
            } else {
                ActivityRing()
                Text(appLocalized(session.phase == .preparing ? "正在准备麦克风…" :
                                  session.isSaving ? "正在保存旁白…" : "正在停止录音…"))
                    .font(.appUI(size: 12.5))
            }
            if session.phase != .finishing {
                Button(appLocalized(session.phase == .recording ? "放弃录音" : "取消")) {
                    session.finish(keep: false)
                }
                .buttonStyle(.editorGhost)
                if session.phase == .recording {
                    Button {
                        session.finish(keep: true)
                    } label: {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2).frame(width: 9, height: 9)
                            Text(appLocalized("停止并添加"))
                        }
                    }
                    .help(appLocalized("停止并添加") + "  ␣")
                    .buttonStyle(.editorPrimary(minHeight: 28))
                    .accessibilityIdentifier("editor.timeline.voiceover.stop")
                }
            }
        }
        .foregroundStyle(EditorTheme.primaryText)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}
