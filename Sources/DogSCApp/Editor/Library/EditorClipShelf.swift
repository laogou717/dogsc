import AppKit
import RecorderCore
import SwiftUI

/// Lists are projections of the committed edit. They don't observe the
/// playback clock or any in-flight trim and never own duplicate clip data.
enum EditorShelfCommand {
    case addSticker, addMask, addZoom, addAudio
    case addTitle(TitleCard)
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

    private func name(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    private var entries: [Entry] {
        let t = store.project.timeline
        var clips = [Entry]()
        switch page {
        case .layers:
            for clip in t.stickerClips {
                clips.append(Entry(.sticker(clip.id), clip.titleCard == nil ? .image : .text,
                                   clip.titleCard?.text ?? name(clip.relativePath), clip.timing))
            }
            for clip in t.animationClips {
                clips.append(Entry(.animation(clip.id), .sparkle, name(clip.sourcePath), clip.timing))
            }
            for clip in t.mosaicClips {
                let spot = clip.style == .spotlight
                clips.append(Entry(.mosaic(clip.id), spot ? .spotlight : .regionBlur, appLocalized(spot ? "突出" : "柔化"), clip.timing))
            }
            for clip in t.videoClips {
                clips.append(Entry(.videoClip(clip.id), .film, name(clip.sourcePath), clip.timing))
            }
        case .sound:
            for clip in t.audioClips {
                clips.append(Entry(.audioClip(clip.id), clip.isMuted ? .speakerOff : .waveform,
                                   name(clip.sourcePath), clip.timing))
            }
        case .movement:
            for clip in t.zoomClips {
                clips.append(Entry(.zoom(clip.id), .zoom,
                                   appLocalized("缩放") + String(format: "  %.1f×", clip.scale),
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
                if page == .sound { audioAssets }
            }
            .padding(.horizontal, 12).padding(.vertical, 14)
        }
        .scrollIndicators(.never)
        .disabled(store.cropPresentation.isActive)
    }

    private var emptyHint: String {
        switch page {
        case .layers: "从素材库拖入图片、动效或视频，也可以直接在画面上添加柔化区域。"
        case .sound: "导入音乐或音效，再点素材旁的加号放到播放头。"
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
            tool("混音与音量", .sliders, .inspect(.audio(.system)))
        case .movement:
            tool("在播放头添加缩放", .plus, .addZoom)
            tool("运镜设置", .sliders, .inspect(.zoomTrack))
        default: EmptyView()
        }
    }

    private func tool(_ title: String, _ icon: AppLineIcon.Kind, _ action: EditorShelfCommand) -> some View {
        Button { command(action) } label: {
            HStack(spacing: 9) {
                AppLineIcon(kind: icon, size: 16).foregroundStyle(EditorTheme.bodyText)
                Text(appLocalized(title)).font(EditorTypography.controlLabel).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 34)
            .foregroundStyle(EditorTheme.primaryText)
            .background(EditorTheme.cardFill, in: RoundedRectangle(cornerRadius: EditorInterfaceRadius.control))
            .contentShape(Rectangle())
        }.buttonStyle(.editorToolbarPress)
    }

    @ViewBuilder private var audioAssets: some View {
        let assets = store.projectBinAssets.filter { $0.kind == .audio }
        if !assets.isEmpty {
            Text(appLocalized("项目音频")).font(EditorTypography.caption)
                .foregroundStyle(EditorTheme.secondaryText).padding(.top, 16).padding(.leading, 5)
            ForEach(assets) { asset in
                Button { store.placeMediaAsset(asset) } label: {
                    HStack(spacing: 7) {
                        AppLineIcon(kind: .waveform, size: 15)
                        Text(asset.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        AppLineIcon(kind: .plus, size: 13)
                    }
                    .font(EditorTypography.controlLabel)
                    .padding(.horizontal, 6).frame(height: 32)
                    .contentShape(Rectangle())
                }.buttonStyle(.editorToolbarPress).help(appLocalized("在播放头添加"))
            }
        }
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
        case .addAudio:
            EditorImportFilePicker.choose(directory: ProjectFiles.package?.deletingLastPathComponent(),
                                          extensions: EditorMediaLibrary.audioExtensions) { urls in
                _ = editorStore.importMediaAssets(urls)
            }
        case .addZoom:
            let time = editorStore.playheadTime()
            if let clip = editorStore.project.zoomAnimations.first(where: { $0.startTime <= time && time < $0.endTime }) {
                performShelfCommand(.inspect(.zoom(clip.id)))
                return
            }
            do {
                let id = try editorStore.createZoom(in: mediaSession, start: time, end: time, duration: transportDuration)
                if let id {
                    performShelfCommand(.inspect(.zoom(id)))
                } else {
                    hostActions.reportError(appLocalized("播放头附近没有空间添加缩放，请先移动播放头。"))
                }
            } catch { hostActions.reportError(error.localizedDescription) }
        case let .inspect(selection, time):
            editorStore.clearWorkspaceSelection()
            if let time { editorStore.seekPlayhead(time) }
            var tracks = timelineTrackVisibility
            switch selection {
            case .zoom, .zoomTrack: tracks.insert(.zoom)
            case .cameraMotion: tracks.insert(.cameraMotion)
            case .screenMotion: tracks.insert(.screenMotion)
            case .audio: break
            default: tracks.formUnion(.overlays)
            }
            if tracks != timelineTrackVisibility { timelineTrackVisibilityBinding.wrappedValue = tracks }
            if !currentPanels.hasInspector { toggleInspector() }
            inspectorRoute.explicitTab = nil
            editorStore.selection = selection
        }
    }
}
