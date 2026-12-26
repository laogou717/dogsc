import RecorderCore
import SwiftUI

/// The choice and the audition remain available before opting in. Only the
/// enabled rows need a fader, aligned to the inspector's normal columns.
struct EditorInteractionSoundControls: View {
    let editorStore: EditorStore
    let playbackController: EditorPlaybackController
    let missingClicks: Bool
    let missingTyping: Bool
    let onError: (String) -> Void

    @State private var previewOwner = UUID()
    private var audition: InteractionSoundAudition { MediaAudition.shared.effect }

    var body: some View {
        let audio = editorStore.previewProject.audio
        EditorParameterGroup {
            row(.motion, title: "运镜音效", id: "editor.audio.motion",
                enabled: binding(\.motionSounds, "切换运镜音效"), action: "更换运镜音效",
                volume: binding(\.soundMix.motionVolume, "调整运镜音量"),
                help: "推近、拉远或明显转动时播放，鼠标跟随时保持安静。")
            row(.click, title: "鼠标点击声", id: "editor.audio.clicks",
                enabled: binding(\.clickSounds, "切换鼠标点击声"), action: "更换点击声",
                volume: binding(\.soundMix.clickVolume, "调整点击音量"), help: "单击时播放，双击时第二声更轻。")
            if audio.clickSounds && missingClicks {
                notice("当前剪辑没有点击记录，可试听音色或存为场景预设。")
                    .accessibilityIdentifier("editor.audio.clicksUnavailable")
            }
            row(.typing, title: "打字声", id: "editor.audio.typing",
                enabled: binding(\.typingSounds, "切换打字声"), action: "更换打字声",
                volume: binding(\.soundMix.typingVolume, "调整打字音量"),
                help: "每次输入响一声。停顿、长按连发和快捷键不发声。")
            if audio.typingSounds && missingTyping {
                notice("当前剪辑没有打字记录，可试听音色或存为场景预设。")
                    .accessibilityIdentifier("editor.audio.typingUnavailable")
            }
        }
        .onChange(of: audio.soundMix) { _, mix in
            if audition.belongs(to: playbackController) { audition.update(mix) }
        }
        .onDisappear {
            if audition.belongs(to: playbackController) { audition.stop() }
        }
    }

    private func notice(_ title: String) -> some View {
        Text(appLocalized(title)).font(EditorTypography.helper)
            .foregroundStyle(EditorTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func binding<T>(_ path: WritableKeyPath<AudioStyle, T>, _ action: String) -> Binding<T> {
        editorAudioBinding(store: editorStore, keyPath: path, actionName: action, onError: onError)
    }

    @ViewBuilder
    private func row(
        _ channel: InteractionSoundChannel, title: String, id: String, enabled: Binding<Bool>,
        action: String, volume: Binding<Double>, help: String
    ) -> some View {
        let mix = binding(\.soundMix, action)
        let selected = channel.choice(in: mix.wrappedValue)
        let active = audition.channel == channel && audition.belongs(to: playbackController)
        let label = appLocalized(title)
        let choice = selected.title
        let playTitle = active ? appLocalized("停止试听") : String(format: appLocalized("试听 %@"), choice)
        HStack(spacing: 8) {
            Button { withAnimation(SpringMotion.snappy) { enabled.wrappedValue.toggle() } } label: {
                Text(label).font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity, minHeight: EditorPropertyRowMetrics.height, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(appLocalized(help)).accessibilityHidden(true)
            InteractionSoundPicker(channel: channel, mix: mix, monitor: playbackController, onError: onError)
                .accessibilityLabel(label).accessibilityValue(choice)
                .accessibilityIdentifier(id + ".voice")
            Button {
                if active { audition.stop(fading: true) }
                else { audition.request(selected, mix: mix.wrappedValue, monitor: playbackController,
                                         owner: previewOwner, hover: false, onError: onError) }
            } label: {
                AppLineIcon(kind: active ? .stop : .play, size: 12)
                    .foregroundStyle(active ? EditorTheme.onAccentFill : EditorTheme.accent)
                    .offset(x: active ? 0 : 0.5)
                    .frame(width: 22, height: 22)
                    .background(active ? EditorTheme.accent : EditorTheme.selectionWash, in: Circle())
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 13))
            .disabled(!active && volume.wrappedValue == 0)
            .help(volume.wrappedValue == 0 ? appLocalized("调高音量后可试听") : playTitle)
            .accessibilityLabel(playTitle)
            .accessibilityIdentifier(id + ".preview")
            EditorToggle(isOn: enabled)
                .accessibilityLabel(label).accessibilityIdentifier(id)
                .help(appLocalized(help))
        }
        .onChange(of: selected) { _, _ in if active { audition.stop() } }
        .onChange(of: enabled.wrappedValue) { _, _ in if active { audition.stop() } }
        if enabled.wrappedValue {
            EditorTransactionalSliderRow(editorStore: editorStore, title: "音量", value: volume, range: 0...1,
                resetValue: channel.volume(in: InteractionSoundMix()), commandScope: .audio, format: .percent,
                accessibilityTitle: String(format: appLocalized("%@音量"), label), onError: onError)
                .accessibilityIdentifier(id + ".volume")
        }
    }
}
