import AVFoundation
import RecorderCore
import SwiftUI

/// These are original tracks from the Mono sound study. The bundle is
/// only a library: a placed sound belongs to the project that used it.
enum EditorSoundCue: String, CaseIterable, Codable {
    case drift = "Drift", radio = "NightRadio", glass = "Glass", sweep = "Sweep"

    var title: String {
        switch self {
        case .drift: "低空飞行"
        case .radio: "夜间电台"
        case .glass: "玻璃和弦"
        case .sweep: "轻扫"
        }
    }

    var kind: AudioClipKind {
        switch self {
        case .drift, .radio: .music
        case .glass, .sweep: .effect
        }
    }

    var url: URL? {
        if let url = Bundle.main.url(forResource: rawValue, withExtension: "m4a", subdirectory: "Support/Soundtrack") {
            return url
        }
        #if DEBUG
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Support/Soundtrack/\(rawValue).m4a")
        if FileManager.default.isReadableFile(atPath: local.path) { return local }
        #endif
        return nil
    }

    static func bundledCopy(at path: String) -> Self? {
        allCases.first { cue in
            let prefix = "assets/score-\(cue.rawValue)-"
            guard path.hasPrefix(prefix), path.hasSuffix(".m4a") else { return false }
            return UUID(uuidString: String(path.dropFirst(prefix.count).dropLast(4))) != nil
        }
    }

    var asset: MediaAsset? {
        url.map { MediaAsset(path: $0.path, kind: .audio, name: appLocalized(title)) }
    }
}

extension EditorStore {
    @discardableResult
    func addScore(_ cue: EditorSoundCue, at time: TimeInterval, duration: TimeInterval,
                  sourceRange: ClosedRange<Double>? = nil, lane: Int? = nil, package: URL? = ProjectFiles.package) throws -> AudioClip {
        guard let file = cue.url, let package, time.isFinite, duration.isFinite, duration > 0 else {
            throw CocoaError(.fileNoSuchFile)
        }
        let sound = try AVAudioFile(forReading: file)
        let seconds = Double(sound.length) / sound.fileFormat.sampleRate
        guard seconds.isFinite, seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
        var timeline = project.timeline
        let fm = FileManager.default
        let existing = timeline.mediaAssets.first {
            guard $0.kind == .audio, $0.path.hasPrefix("assets/score-\(cue.rawValue)-"),
                  let url = ProjectStore.resolve(relativePath: $0.path, session: .init(packageURL: package))
            else { return false }
            return fm.contentsEqual(atPath: url.path, andPath: file.path)
        }
        let path = existing?.path ?? "assets/score-\(cue.rawValue)-\(UUID().uuidString).m4a"
        if existing == nil {
            timeline.mediaAssets.append(MediaAsset(path: path, kind: .audio, name: appLocalized(cue.title)))
        }
        let range = try AudioDropPlacement.sourceSpan(sourceRange, duration: seconds)
        let length = range.upperBound - range.lowerBound
        let timing = AudioDropPlacement.timing(at: time, length: length, duration: duration)
        let music = cue.kind == .music
        let defaults = EditorAudioClipDefaults(kind: cue.kind, scoreDuration: timing.duration)
        var clip = AudioClip(timing: timing, sourcePath: path, sourceStart: range.lowerBound,
                             volume: defaults.volume, fadeIn: defaults.fadeIn, fadeOut: defaults.fadeOut, kind: cue.kind)
        // Prefer the previewed row. Recheck overlap now that the file's
        // exact duration is known. The store validates track locks on commit.
        clip.lane = AudioDropPlacement.lane(for: clip.timing, preferred: lane ?? clip.lane,
            clips: timeline.audioClips, locks: lane == nil ? [] : trackLocks.tracks)
        timeline.audioClips.append(clip)
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try apply(command, actionName: appLocalized(music ? "添加音乐" : "添加音效"), registersUndo: true) {
            if existing == nil {
                let url = try ProjectStore.destinationForArtwork(path, in: package)
                try fm.copyItem(at: file, to: url)
            }
        }
        selection = .audioClip(clip.id)
        return clip
    }
}

struct EditorSoundShelf: View {
    let store: EditorStore
    let command: (EditorShelfCommand) -> Void
    @Environment(\.libraryPageActive) private var active
    @ObservedObject private var library = AssetLibrary.shared

    var body: some View {
        let favorites = library.entries.filter { $0.favorite && $0.kind == .audio }
        return LazyVStack(alignment: .leading, spacing: 10) {
            if !favorites.isEmpty {
                section("收藏的声音")
                ForEach(favorites) { entry in
                    let asset = MediaAsset(id: entry.id, path: entry.path, kind: .audio, name: entry.name)
                    favoriteSound(asset)
                }
            }
            section("原创配乐")
            sounds(.music)
            section("短音效")
            sounds(.effect)
        }
        .onChange(of: active) { _, here in if !here { endPreview() } }
        .onDisappear { if active { endPreview() } }
    }

    private func endPreview() {
        MediaAudition.shared.stop()
        let monitor = EditorAssetMonitor.shared
        if monitor.playback.audioSource != nil { monitor.returnToProgramme() }
    }

    /// A star uses the same independent library copy and drag payload as
    /// the media browser. Inserting it registers a source in this project.
    private func favoriteSound(_ asset: MediaAsset) -> some View {
        let path = asset.path
        let source = store.mediaExcerpt(for: path)
        return EditorSoundTile(asset: asset, source: source, origin: .library,
                               command: command, favorite: true, toggleFavorite: {
            do {
                if MediaAudition.shared.loadedPath == path { MediaAudition.shared.stop() }
                if EditorAssetMonitor.shared.playback.audioSource === source { EditorAssetMonitor.shared.returnToProgramme() }
                try library.toggleFavorite(path: path, kind: .audio, name: asset.name)
            } catch { store.reportError?(appErrorDescription(error)) }
        }) {
            MediaAudition.shared.stop()
            let monitor = EditorAssetMonitor.shared
            let marks = source.range
            if marks == nil { monitor.returnToProgramme() }
            let target = store.importMediaAssets([URL(fileURLWithPath: path)]).first
            if let target { store.placeMediaAsset(target, sourceRange: marks) }
        }
    }

    private func section(_ title: String) -> some View {
        Text(appLocalized(title)).font(EditorTypography.caption)
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.top, 4).padding(.leading, 2)
    }

    private func sounds(_ kind: AudioClipKind) -> some View {
        ForEach(EditorSoundCue.allCases.filter { $0.kind == kind }, id: \.self) { cue in
            if let asset = cue.asset {
                let source = store.mediaExcerpt(for: asset.path)
                EditorSoundTile(asset: asset, source: source, origin: .score(cue), command: command) {
                    command(.addScore(cue, source.range))
                }
            }
        }
    }
}

struct EditorSoundTile: View {
    let asset: MediaAsset
    let source: EditorMediaExcerpt
    let origin: EditorMediaDrag.AudioOrigin
    let command: (EditorShelfCommand) -> Void
    var favorite = false
    var toggleFavorite: (() -> Void)?
    var gridWidth: CGFloat?
    var selected = false
    var focused = false
    var select: (() -> Void)?
    let add: () -> Void
    @State private var hovered = false
    @State private var hint: Double?

    private func provider() -> NSItemProvider {
        EditorMediaDrag.provider(for: origin.item(asset, range: source.range), isAudio: true)
    }

    private func openPreview() {
        if let select { select() }
        else { EditorAssetMonitor.shared.preview(asset, at: source.path, audio: source, audioOrigin: origin) }
    }

    var body: some View {
        Group {
            if let gridWidth { thumbnail(gridWidth) }
            else { row }
        }
        .onHover { hovered = $0; if !$0 { hint = nil } }
    }

    private var waveform: some View {
        EditorAudioWaveform(source: source, title: asset.displayName, hovered: hovered,
                            audition: { command(.audition(source, from: $0)) }, provider: provider, hint: $hint)
    }

    private var action: String { source.isPlaying ? "暂停试听" : "试听" }
    private var insertLabel: String { source.range == nil ? "在播放头添加" : "添加选段到播放头" }

    private var row: some View {
        let playing = source.isPlaying
        let title = asset.displayName
        let action = appLocalized(self.action)
        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                Button { command(.audition(source)) } label: {
                    AppLineIcon(kind: playing ? .pause : .play, size: 11)
                        .foregroundStyle(playing ? EditorTheme.onAccentFill : EditorTheme.accent)
                        .frame(width: 26, height: 26)
                        .background(playing ? EditorTheme.accent : EditorTheme.selectionWash, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityLabel(action + " " + title)
                .help(action)
                GeometryReader { space in
                    HStack(spacing: 4) {
                        Text(verbatim: title).font(EditorTypography.controlLabel)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        EditorAudioReadout(source: source, hint: $hint, width: space.size.width)
                            .layoutPriority(1)
                    }
                    .frame(height: space.size.height)
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .onTapGesture(perform: openPreview)
                .onDrag(provider) { EditorAudioDragLabel(title: title) }
                if source.range != nil {
                    Button { source.select(nil) } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(EditorTheme.secondaryText)
                            .frame(width: 20, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.editorToolbarPress)
                    .accessibilityLabel(appLocalized("恢复整段"))
                    .help(appLocalized("恢复整段"))
                }
                if let toggleFavorite, favorite || hovered {
                    EditorMediaCardActions(items: [star(toggleFavorite)])
                }
                MediaInsertButton(hovered: hovered, label: insertLabel, action: add)
            }
            waveform.frame(height: 26)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(playing || selected ? EditorTheme.selectionWash : EditorTheme.cardFill,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(focused ? EditorTheme.focus : EditorTheme.chrome(0.22), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func star(_ toggle: @escaping () -> Void) -> EditorMediaCardActions.Item {
        .init(id: "favorite", symbol: favorite ? .starFilled : .star,
              help: favorite ? "取消收藏" : "收藏，所有项目都能在素材库里找到它",
              selected: favorite, action: toggle)
    }

    private var thumbnailButtons: [EditorMediaCardActions.Item] {
        var items: [EditorMediaCardActions.Item] = []
        if hovered || source.isPlaying {
            items.append(.init(id: "audition", symbol: source.isPlaying ? .pause : .play, help: action) {
                command(.audition(source))
            })
        }
        if let toggleFavorite, hovered || favorite { items.append(star(toggleFavorite)) }
        return items
    }

    private func thumbnail(_ width: CGFloat) -> some View {
        let metrics = EditorMediaTileMetrics(width: width)
        let compact = width < 104
        let buttons = thumbnailButtons
        let badgeSpace = width - CGFloat(buttons.count) * (EditorMediaTileMetrics.hitSize + metrics.actionGap)
        return VStack(alignment: .leading, spacing: 4) {
            EditorMediaThumbnail(selected: selected, isFocused: focused, hovered: hovered) {
                ZStack {
                    // The artwork around the waveform retains the normal bin
                    // selection and drag gestures. The handles have their own hit area.
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(EditorTheme.cardFill)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: openPreview)
                        .onDrag(provider) { EditorAudioDragLabel(title: asset.displayName) }
                    waveform
                        .padding(.top, 21 + metrics.iconPadding)
                        .padding(.bottom, compact ? 3 : 19)
                        .padding(.horizontal, 3)
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            if compact, source.duration > 0, badgeSpace >= (source.duration >= 3600 ? 52 : 40) {
                                EditorAudioBadge(source: source, hint: .constant(nil), width: width)
                                    .padding([.leading, .top], metrics.timeInset)
                            }
                            Spacer(minLength: 0)
                            EditorMediaCardActions(items: buttons, tileWidth: width)
                        }
                        Spacer(minLength: 0)
                        if source.duration > 0 && !compact {
                            EditorAudioBadge(source: source, hint: $hint, width: width)
                                .padding(metrics.timeInset)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }
            HStack(spacing: 2) {
                Group {
                    if compact, let hint {
                        Text(verbatim: EditorView.transportTimestamp(hint)).monospacedDigit()
                            .minimumScaleFactor(0.76)
                    } else {
                        Text(verbatim: asset.displayName).truncationMode(.middle)
                    }
                }
                .font(.appUI(size: compact && hint != nil ? 10 : 12, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(hovered ? EditorTheme.primaryText : EditorTheme.bodyText)
                .contentShape(Rectangle())
                .help(asset.name)
                .onTapGesture(perform: openPreview)
                .onDrag(provider) { EditorAudioDragLabel(title: asset.displayName) }
                MediaInsertButton(hovered: hovered, label: insertLabel, action: add)
            }
            .frame(minHeight: 20)
        }
    }
}

private struct EditorAudioBadge: View {
    let source: EditorMediaExcerpt
    @Binding var hint: Double?
    let width: CGFloat
    var body: some View {
        let text: String
        if width < 104 {
            let active = source.isPlaying || source.elapsed > 0
            let time = active ? source.elapsed : source.length
            text = source.length < 10 ? EditorMediaTimeBadge.precise(time, width: width)
                : EditorMediaTimeBadge.duration(active ? time.rounded(.down) : time)
        } else if !source.isPlaying, let hint {
            text = EditorView.transportTimestamp(hint)
        } else if source.isPlaying || source.elapsed > 0 {
            text = EditorAudioReadout.elapsed(source.elapsed, for: source.length)
        } else {
            text = source.range == nil ? EditorMediaTimeBadge.duration(source.duration) : EditorView.transportTimestamp(source.length)
        }
        return EditorMediaTimeBadge(text: text, tileWidth: width)
    }
}

private struct EditorAudioReadout: View {
    let source: EditorMediaExcerpt
    @Binding var hint: Double?
    let width: CGFloat

    static func elapsed(_ seconds: Double, for length: Double) -> String {
        length < 10 ? EditorView.transportTimestamp(seconds) : EditorMediaTimeBadge.duration(seconds.rounded(.down))
    }

    var body: some View {
        let length = source.length
        let current = source.elapsed
        let active = source.isPlaying || current > 0
        let compact = width < (length >= 3600 || length < 10 ? 194 : 158)
        if length > 0 {
            HStack(spacing: 3) {
                if !source.isPlaying, let hint {
                    Text(verbatim: EditorView.transportTimestamp(hint)).foregroundStyle(EditorTheme.focus)
                } else {
                    if active {
                        Text(verbatim: Self.elapsed(current, for: length)).foregroundStyle(EditorTheme.focus)
                        if !compact { Text(verbatim: "/") }
                    }
                    if !active || !compact {
                        let precise = source.range != nil && (!active || length < 10)
                        Text(verbatim: precise ? EditorView.transportTimestamp(length) : EditorMediaTimeBadge.duration(length))
                    }
                }
            }
            .font(EditorTypography.caption).monospacedDigit().lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(EditorTheme.secondaryText)
        }
    }
}
