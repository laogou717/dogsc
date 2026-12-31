import AppKit
import RecorderCore
import SwiftUI

/// Lists are projections of the committed edit. They don't observe the
/// playback clock or any in-flight trim and never own duplicate clip data.
enum EditorShelfCommand {
    case titleScene(TitleScene, onMain: Bool)
    case titleTemplate(UUID, String, onMain: Bool? = nil)
    case sticker(String)
    case stickerEffect(MosaicEffectStyle)
    case movement(ZoomPaceMode)
    case addTitle(TitleCard)
    case audition(EditorMediaExcerpt, from: Double? = nil)
    case addScore(EditorSoundCue, ClosedRange<Double>?)
    case inspect(EditorSelection, at: TimeInterval? = nil)
}

struct EditorClipShelf: View {
    let store: EditorStore
    let command: (EditorShelfCommand) -> Void

    private struct Entry: Identifiable {
        let id: EditorSelection
        let icon: AppLineIcon.Kind
        let title: String
        let start: Double
        let duration: Double
        init(_ id: EditorSelection, _ icon: AppLineIcon.Kind, _ title: String, _ start: Double, _ duration: Double) {
            self.id = id
            self.icon = icon
            self.title = title
            self.start = start
            self.duration = duration
        }
        init(_ id: EditorSelection, _ icon: AppLineIcon.Kind, _ title: String, _ time: OverlayTiming) {
            self.init(id, icon, title, time.startTime, time.duration)
        }
    }

    private var entries: [Entry] {
        let t = store.project.timeline
        let names = EditorClipNames(t.mediaAssets)
        return t.audioClips.map { clip in
            Entry(.audioClip(clip.id), clip.isMuted ? .speakerOff : .waveform, names.audio(clip), clip.timing)
        }.sorted { $0.start < $1.start }
    }

    var body: some View {
        let clips = entries
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                EditorSoundShelf(store: store, command: command)
                if !clips.isEmpty {
                    Rectangle().fill(EditorTheme.hairline).frame(height: 0.7)
                    HStack {
                        Text(appLocalized("时间线上的音频"))
                        Spacer()
                        Text("\(clips.count)").monospacedDigit()
                    }
                    .font(EditorTypography.caption)
                    .foregroundStyle(EditorTheme.secondaryText)
                    .padding(.horizontal, 5).padding(.vertical, 9)
                    ForEach(clips) { row($0) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 14)
        }
        .scrollIndicators(.never)
        .disabled(store.cropPresentation.isActive)
    }

    private func row(_ entry: Entry) -> some View {
        let selected = store.selection == entry.id
        return Button { command(.inspect(entry.id, at: entry.start)) } label: {
            HStack(spacing: 10) {
                AppLineIcon(kind: entry.icon, size: 17)
                    .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.bodyText)
                    .frame(width: 28, height: 28)
                    .background(selected ? EditorTheme.panelRaised : EditorTheme.controlWell,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .lineLimit(1).truncationMode(.middle)
                        .font(EditorTypography.controlLabel)
                        .foregroundStyle(selected ? EditorTheme.focus : EditorTheme.primaryText)
                    Text(EditorView.transportTimestamp(entry.start) + String(format: "    %.1fs", entry.duration))
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(EditorTheme.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7).frame(height: 48)
            .background(selected ? EditorTheme.selectionWash : .clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.editorToolbarPress)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension EditorView {
    func performShelfCommand(_ action: EditorShelfCommand) {
        guard !isCropping else { return }
        switch action {
        case let .titleScene(scene, onMain): placeTitleScene(scene, onMain: onMain)
        case let .titleTemplate(id, digest, onMain): placeSavedTitle(id, digest: digest, onMain: onMain)
        case let .sticker(id): placeShelfSticker(id)
        case let .stickerEffect(style):
            guard mediaSession.outputDuration > 0 else {
                hostActions.reportError(appLocalized("请先在主轨道添加画面，再添加贴图。"))
                return
            }
            do {
                let start = overlayInsertionTime
                let id = try editorStore.addMosaic(at: start, outputDuration: mediaSession.outputDuration,
                                                   style: style, actionName: style == .spotlight ? "添加突出" : "添加柔化")
                EditorAssetMonitor.shared.returnToProgramme()
                playbackController.pause(revealingPlayhead: false)
                performShelfCommand(.inspect(.mosaic(id), at: start))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case let .addTitle(title):
            do {
                let clip = try editorStore.addTitle(title, at: overlayInsertionTime, duration: mediaSession.outputDuration)
                EditorAssetMonitor.shared.returnToProgramme()
                playbackController.pause(revealingPlayhead: false)
                performShelfCommand(.inspect(.sticker(clip.id), at: clip.titlePreviewTime))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case let .audition(source, point):
            playbackController.pause(revealingPlayhead: false)
            let preview = EditorAssetMonitor.shared.playback
            if preview.audioSource === source {
                preview.audition(from: point)
            } else {
                if preview.audioSource != nil { EditorAssetMonitor.shared.returnToProgramme() }
                else { preview.pause() }
                MediaAudition.shared.toggle(source, from: point) { hostActions.reportError($0) }
            }
        case let .addScore(cue, range):
            do {
                MediaAudition.shared.stop()
                EditorAssetMonitor.shared.returnToProgramme()
                let clip = try editorStore.addScore(cue, at: overlayInsertionTime, duration: mediaSession.outputDuration, sourceRange: range)
                playbackController.pause(revealingPlayhead: false)
                performShelfCommand(.inspect(.audioClip(clip.id), at: clip.timing.startTime))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case let .movement(pace):
            do {
                let id = try editorStore.placeMovement(pace, at: editorStore.playheadTime(),
                                                       in: mediaSession, duration: transportDuration)
                playbackController.pause(revealingPlayhead: false)
                EditorAssetMonitor.shared.returnToProgramme()
                performShelfCommand(.inspect(.zoom(id)))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case let .inspect(selection, time):
            editorStore.clearWorkspaceSelection()
            if let time { editorStore.seekPlayhead(time) }
            editorStore.trackReveal.send(selection)
            inspectorRoute.explicitTab = nil
            inspectorRoute.page = EditorInspectorRouting.page(for: selection)
            editorStore.selection = selection
            if !currentPanels.hasInspector { toggleInspector() }
        }
    }
}
