import RecorderCore
import SwiftUI

extension InteractionSoundChoice {
    var title: String {
        switch self {
        case .motion(.original): appLocalized("原版运镜")
        case .motion(.bass): appLocalized("低频推进")
        case .click(.quiet): appLocalized("静音微动")
        case .click(.crisp): appLocalized("清脆微动")
        case .click(.trackpad): appLocalized("触控板")
        case .typing(.felt): appLocalized("毛毡键盘")
        case .typing(.walnut): appLocalized("胡桃木")
        case .typing(.laptop): appLocalized("轻薄键盘")
        case .typing(.typewriter): appLocalized("复古打字机")
        }
    }
}

struct InteractionSoundPicker: View {
    let channel: InteractionSoundChannel
    @Binding var mix: InteractionSoundMix
    let monitor: EditorPlaybackController
    let onError: (String) -> Void
    @State private var open = false
    @State private var owner = UUID()
    private var audition: InteractionSoundAudition { MediaAudition.shared.effect }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                Text(channel.choice(in: mix).title).font(EditorTypography.controlLabel).lineLimit(1).minimumScaleFactor(0.9)
                AppLineIcon(kind: .chevronDown, size: 12)
            }
            .foregroundStyle(EditorTheme.bodyText)
            .padding(.horizontal, 6).frame(height: 26).contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle())
        .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
        .help(appLocalized("悬停试听，点按名称或波形选用。"))
        .editorPopoverKeyboardEntry { open = true }
        .editorPopover(isPresented: $open, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                ForEach(channel.choices, id: \.self) { option in
                    InteractionSoundOption(option: option, selected: option == channel.choice(in: mix),
                        mix: mix, monitor: monitor, owner: owner, onError: onError) {
                            audition.dismiss(owner: owner)
                            open = false
                            if option != channel.choice(in: mix) { mix = option.applying(to: mix) }
                        }
                }
            }
            .padding(4).frame(width: 264)
        }
        .onChange(of: open) { _, shown in if !shown { audition.dismiss(owner: owner) } }
        .onDisappear { audition.dismiss(owner: owner) }
    }
}

struct InteractionSoundOption: View {
    let option: InteractionSoundChoice
    let selected: Bool
    let mix: InteractionSoundMix
    let monitor: EditorPlaybackController
    let owner: UUID
    let onError: (String) -> Void
    let onSelect: () -> Void
    var audition: InteractionSoundAudition = MediaAudition.shared.effect
    @State private var peaks: [Double] = []
    @State private var hovered = false
    private var playing: Bool { audition.owner == owner && audition.choice == option }

    var body: some View {
        let active = playing
        let previewTitle = active ? appLocalized("停止试听") : String(format: appLocalized("试听 %@"), option.title)
        HStack(spacing: 0) {
            Button {
                if playing { audition.dismiss(owner: owner) }
                else { listen(hover: false) }
            } label: {
                AppLineIcon(kind: active ? .stop : .play, size: 11)
                    .foregroundStyle(active ? EditorTheme.accent : EditorTheme.secondaryText)
                    .frame(width: 29, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!active && option.channel.volume(in: mix) == 0)
            .accessibilityLabel(previewTitle)
            .help(option.channel.volume(in: mix) == 0 ? appLocalized("调高音量后可试听") : previewTitle)

            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Text(option.title).font(.appUI(size: 13)).lineLimit(1).minimumScaleFactor(0.86)
                        .frame(width: 90, alignment: .leading)
                    waveform(playing: active)
                    EditorSymbol("checkmark", size: 13)
                        .foregroundStyle(EditorTheme.primaryText).frame(width: 16)
                        .opacity(selected ? 1 : 0).accessibilityHidden(true)
                }
                .padding(.trailing, 8).frame(height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .appButtonKeyboardFocus(in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
            .accessibilityLabel(option.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onKeyPress(.return) { onSelect(); return .handled }
        }
        .foregroundStyle(EditorTheme.bodyText)
        .background(EditorTheme.chrome(hovered ? EditorStateWash.hover : 0),
                    in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous))
        .contentShape(Rectangle())
        .onHover { over in
            guard hovered != over else { return }
            hovered = over
            if over {
                if !playing { listen(hover: true) }
            } else {
                audition.dismiss(owner: owner, leaving: option)
            }
        }
        .task(id: option) {
            if let sample = try? await InteractionAuditionLibrary.shared.sample(for: option), !Task.isCancelled {
                peaks = sample.peaks
            }
        }
    }

    private func listen(hover: Bool) {
        audition.request(option, mix: mix, monitor: monitor, owner: owner, hover: hover, onError: onError)
    }

    private func waveform(playing: Bool) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !playing)) { _ in
            let fraction = playing ? audition.progress : 0
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    EditorTheme.secondaryText.opacity(0.65)
                    EditorTheme.accent.frame(width: geo.size.width * fraction)
                }
                .mask { WaveformBars(samples: peaks) }
            }
        }
        .frame(height: 21)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
    }
}
