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
                  lane: Int? = nil, package: URL? = ProjectFiles.package) throws -> AudioClip {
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
        let start = min(max(time, 0), max(0, duration - 0.25))
        let length = min(seconds, duration - start)
        let music = cue.kind == .music
        var clip = AudioClip(timing: OverlayTiming(startTime: start, duration: length), sourcePath: path,
                             volume: music ? 0.4 : 0.9, fadeIn: music ? min(0.8, length / 4) : 0,
                             fadeOut: music ? min(1.5, length / 3) : 0, kind: cue.kind)
        if let lane {
            clip.lane = lane
        } else {
            let occupied = Set(timeline.audioClips.compactMap { other in
                other.timing.startTime < start + length && start < other.timing.endTime ? other.lane : nil
            })
            while occupied.contains(clip.lane) { clip.lane += 1 }
        }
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

    var body: some View {
        let assets = store.projectBinAssets.filter { $0.kind == .audio && EditorSoundCue.bundledCopy(at: $0.path) == nil }
        LazyVStack(alignment: .leading, spacing: 10) {
            if !assets.isEmpty {
                section("项目音频")
                ForEach(assets) { asset in
                    EditorSoundTile(asset: asset, item: .asset(asset.id), command: command) {
                        MediaAudition.shared.stop()
                        let marks = EditorAssetMonitor.shared.sourceRange(forPath: ProjectFiles.resolve(asset.path))
                        EditorAssetMonitor.shared.returnToProgramme()
                        store.placeMediaAsset(asset, sourceRange: marks)
                    }
                }
            }
            section("原创配乐")
            sounds(.music)
            section("短音效")
            sounds(.effect)
        }
        .onChange(of: active) { _, here in if !here { MediaAudition.shared.stop() } }
        .onDisappear { if active { MediaAudition.shared.stop() } }
    }

    private func section(_ title: String) -> some View {
        Text(appLocalized(title)).font(EditorTypography.caption)
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.top, 4).padding(.leading, 2)
    }

    private func sounds(_ kind: AudioClipKind) -> some View {
        ForEach(EditorSoundCue.allCases.filter { $0.kind == kind }, id: \.self) { cue in
            if let asset = cue.asset {
                EditorSoundTile(asset: asset, item: .score(cue), command: command) {
                    command(.addScore(cue))
                }
            }
        }
    }
}

private struct EditorSoundTile: View {
    let asset: MediaAsset
    let item: EditorMediaDrag.Item
    let command: (EditorShelfCommand) -> Void
    let add: () -> Void
    @ObservedObject private var audition = MediaAudition.shared
    @State private var samples = [Double]()
    @State private var duration: Double?
    @Environment(\.libraryPageActive) private var active
    private var path: String { ProjectFiles.resolve(asset.path) }
    private var playing: Bool { audition.playingPath == path }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 7) {
                Button { command(.audition(path)) } label: {
                    AppLineIcon(kind: playing ? .stop : .play, size: 11)
                        .foregroundStyle(playing ? EditorTheme.onAccentFill : EditorTheme.accent)
                        .frame(width: 26, height: 26)
                        .background(playing ? EditorTheme.accent : EditorTheme.selectionWash, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityLabel(appLocalized(playing ? "停止试听" : "试听") + " " + asset.displayName)
                .help(appLocalized(playing ? "停止试听" : "试听"))
                Text(verbatim: asset.displayName).font(EditorTypography.controlLabel)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let duration {
                    Text(EditorMediaTimeBadge.duration(duration)).font(EditorTypography.caption)
                        .monospacedDigit().foregroundStyle(EditorTheme.secondaryText)
                }
                Button(action: add) {
                    AppLineIcon(kind: .plus, size: 14)
                        .foregroundStyle(EditorTheme.bodyText)
                        .frame(width: 24, height: 24)
                        .background(EditorTheme.controlWell, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .accessibilityLabel(appLocalized("在播放头添加") + " " + asset.displayName)
                .help(appLocalized("在播放头添加"))
            }
            WaveformBars(samples: samples, ink: EditorTheme.accent.opacity(playing ? 1 : 0.68))
                .frame(height: 21)
        }
        .padding(10)
        .background(playing ? EditorTheme.selectionWash : EditorTheme.cardFill,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onDrag { EditorMediaDrag.provider(for: item) }
        .task(id: active ? path : nil) {
            guard active else { return }
            let cache = MediaThumbnailCache.shared
            let length = await cache.duration(for: path)
            guard !Task.isCancelled else { return }
            duration = length
            let bars = await cache.waveform(for: asset)
            if !Task.isCancelled { samples = bars }
        }
    }
}
