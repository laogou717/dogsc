import AppKit
import RecorderCore
import SwiftUI

/// Lists are projections of the committed edit. They don't observe the
/// playback clock or any in-flight trim and never own duplicate clip data.
enum EditorShelfCommand {
    case addSticker, addMask, addAudio
    case movement(ZoomPaceMode)
    case addTitle(TitleCard)
    case audition(String), addScore(EditorSoundCue)
    case inspect(EditorSelection, at: TimeInterval? = nil)
}

struct EditorClipShelf: View {
    let page: EditorLibraryPanel.Page
    let store: EditorStore
    var session: EditorMediaSession?
    var clock: EditorPlaybackRestingClock?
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
        case .layers:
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
        case .movement:
            for clip in t.zoomClips {
                clips.append(Entry(.zoom(clip.id), .zoom,
                                   clip.paceMode.libraryTitle + String(format: "  %.1f×", clip.scale),
                                   clip.startTime, clip.endTime - clip.startTime))
            }
            for clip in t.screenMotionClips {
                clips.append(Entry(.screenMotion(clip.id), .cube, appLocalized("屏幕 3D"),
                                   clip.timing.startTime, clip.timing.endTime - clip.timing.startTime))
            }
            for clip in t.cameraMotionClips {
                clips.append(Entry(.cameraMotion(clip.id), .camera, appLocalized("摄像运动"),
                                   clip.timing.startTime, clip.timing.endTime - clip.timing.startTime))
            }
        default: break
        }
        return clips.sorted { $0.start < $1.start }
    }

    var body: some View {
        let clips = entries
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                tools.padding(.bottom, 8)
                if page == .sound { EditorSoundShelf(store: store, command: command) }
                Rectangle().fill(EditorTheme.hairline).frame(height: 0.7)
                HStack {
                    Text(appLocalized(page == .sound ? "音频片段" : "时间线"))
                    Spacer()
                    Text("\(clips.count)").monospacedDigit()
                }
                .font(EditorTypography.caption)
                .foregroundStyle(EditorTheme.secondaryText)
                .padding(.horizontal, 5).padding(.vertical, 9)
                if clips.isEmpty {
                    Text(appLocalized(emptyHint))
                        .font(EditorTypography.controlLabel)
                        .foregroundStyle(EditorTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 5).padding(.top, 5)
                } else {
                    ForEach(clips) { row($0) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 14)
        }
        .scrollIndicators(.never)
        .disabled(store.cropPresentation.isActive)
    }

    private var emptyHint: String {
        switch page {
        case .layers: "从素材库拖入图片、动效或视频，也可以直接在画面上添加柔化区域。"
        case .sound: "点按试听，用加号插入或拖到时间线。"
        default: "在播放头添加缩放，也可以在运镜轨道上拖出一段范围。"
        }
    }

    @ViewBuilder private var tools: some View {
        switch page {
        case .layers:
            tool("添加标题", .text, .addTitle(TitleCard(text: appLocalized("输入标题"))))
            EditorTitleShelf { command(.addTitle($0)) }
                .padding(.vertical, 5)
            tool("添加贴图", .photoAdd, .addSticker)
            tool("柔化或突出", .spotlight, .addMask)
        case .sound:
            tool("导入音频", .plus, .addAudio)
            if let session, session.hasSystemAudio || session.hasMicrophoneAudio {
                tool("混音与音量", .sliders, .inspect(.audio(session.hasSystemAudio ? .system : .microphone)))
            }
        case .movement:
            EditorMovementShelf(store: store, session: session, clock: clock, command: command)
            tool("缩放设置", .sliders, .inspect(.zoomTrack))
            tool("屏幕 3D", .cube, .inspect(.screenMotionTrack))
            if session?.hasCameraVideo == true {
                tool("摄像头", .camera, .inspect(.camera))
            }
        default: EmptyView()
        }
    }

    private func tool(_ title: String, _ icon: AppLineIcon.Kind, _ action: EditorShelfCommand) -> some View {
        Button { command(action) } label: {
            HStack(spacing: 9) {
                AppLineIcon(kind: icon, size: 16).foregroundStyle(EditorTheme.bodyText)
                Text(appLocalized(title)).font(EditorTypography.controlLabel).lineLimit(1)
                Spacer(minLength: 4)
                if case .inspect = action {
                    AppLineIcon(kind: .chevron, size: 12).foregroundStyle(EditorTheme.secondaryText)
                        .accessibilityHidden(true)
                }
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
        case let .audition(path):
            playbackController.pause(revealingPlayhead: false)
            EditorAssetMonitor.shared.playback.pause()
            MediaAudition.shared.toggle(path) { hostActions.reportError($0) }
        case let .addScore(cue):
            do {
                MediaAudition.shared.stop()
                let clip = try editorStore.addScore(cue, at: overlayInsertionTime, duration: mediaSession.outputDuration)
                playbackController.pause(revealingPlayhead: false)
                performShelfCommand(.inspect(.audioClip(clip.id), at: clip.timing.startTime))
            } catch { hostActions.reportError(appErrorDescription(error)) }
        case .addAudio:
            EditorImportFilePicker.choose(directory: ProjectFiles.package?.deletingLastPathComponent(),
                                          extensions: EditorMediaLibrary.audioExtensions) { urls in
                _ = editorStore.importMediaAssets(urls)
            }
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
