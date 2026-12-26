import AppKit
import RecorderCore
import SwiftUI

/// Lists are projections of the committed edit. They don't observe the
/// playback clock or any in-flight trim and never own duplicate clip data.
enum EditorShelfCommand {
    case addSticker, addMask
    case movement(ZoomPaceMode)
    case addTitle(TitleCard)
    case audition(EditorMediaExcerpt, from: Double? = nil)
    case addScore(EditorSoundCue, ClosedRange<Double>?)
    case inspect(EditorSelection, at: TimeInterval? = nil)
}

struct EditorClipShelf: View {
    let page: EditorLibraryPanel.Page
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
        var clips = [Entry]()
        switch page {
        case .titles:
            let names = EditorClipNames(t.mediaAssets)
            for clip in t.stickerClips {
                clips.append(Entry(.sticker(clip.id), clip.titleCard == nil ? .image : .text,
                                   clip.titleCard?.text ?? names.image(clip.relativePath), clip.timing))
            }
            let motions = HTMLMotionEditing.DisplayNames(assets: t.mediaAssets)
            for clip in t.animationClips {
                clips.append(Entry(.animation(clip.id), .sparkle, motions.name(for: clip.sourcePath), clip.timing))
            }
            for clip in t.mosaicClips {
                let spot = clip.style == .spotlight
                clips.append(Entry(.mosaic(clip.id), spot ? .spotlight : .regionBlur, appLocalized(spot ? "突出" : "柔化"), clip.timing))
            }
            for clip in t.videoClips {
                clips.append(Entry(.videoClip(clip.id), .film, names.video(clip, in: store.project), clip.timing))
            }
        case .sound:
            let names = EditorClipNames(t.mediaAssets)
            for clip in t.audioClips {
                clips.append(Entry(.audioClip(clip.id), clip.isMuted ? .speakerOff : .waveform,
                                   names.audio(clip), clip.timing))
            }
        default: break
        }
        return clips.sorted { $0.start < $1.start }
    }

    var body: some View {
        let clips = entries
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                if page == .sound {
                    EditorSoundShelf(store: store, command: command)
                } else {
                    tools.padding(.bottom, 8)
                }
                if !clips.isEmpty {
                    Rectangle().fill(EditorTheme.hairline).frame(height: 0.7)
                    HStack {
                        Text(appLocalized(page == .sound ? "时间线上的音频" : "时间线"))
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

    @ViewBuilder private var tools: some View {
        tool("添加标题", .text, .addTitle(TitleCard(text: appLocalized("输入标题"))))
        EditorTitleShelf { command(.addTitle($0)) }
            .padding(.vertical, 5)
        tool("添加贴图", .photoAdd, .addSticker)
        tool("柔化或突出", .spotlight, .addMask)
    }

    private func tool(_ title: String, _ icon: AppLineIcon.Kind, _ action: EditorShelfCommand) -> some View {
        Button { command(action) } label: {
            HStack(spacing: 9) {
                AppLineIcon(kind: icon, size: 16).foregroundStyle(EditorTheme.bodyText)
                Text(appLocalized(title)).font(EditorTypography.controlLabel).lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10).frame(height: 34)
            .foregroundStyle(EditorTheme.primaryText)
            .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
            .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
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
        case .addSticker: addStickerAtPlayhead()
        case let .addTitle(title):
            do {
                let clip = try editorStore.addTitle(title, at: overlayInsertionTime, duration: mediaSession.outputDuration)
                EditorAssetMonitor.shared.returnToProgramme()
                playbackController.pause(revealingPlayhead: false)
                performShelfCommand(.inspect(.sticker(clip.id), at: clip.titlePreviewTime))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case .addMask: addMosaicAtPlayhead()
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
