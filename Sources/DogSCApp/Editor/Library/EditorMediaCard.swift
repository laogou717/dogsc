import AVFoundation
import AppKit
import ImageIO
import RecorderCore
import SwiftUI

/// Grid artwork can be as small as 64 × 40. Shrink the badges, never
/// their hit targets. Leave enough height for the time in the other corner.
struct EditorMediaTileMetrics {
    let width: CGFloat
    static let hitSize: CGFloat = 22
    private var scale: CGFloat { min(1, max(0, (width - 64) / 82)) }
    // Keep continuous tile sizing, but give both the plate and its glyph
    // whole-point sides. Otherwise SwiftUI rounds their two edges separately
    // at each grid origin and identical stars can be a pixel wider or taller.
    var iconPlate: CGFloat { (13 + 8 * scale).rounded(.down) }
    func symbolSize(for symbol: AppLineIcon.Kind) -> CGFloat {
        let star = symbol == .star || symbol == .starFilled
        return (iconPlate * (star ? 0.74 : 0.66)).rounded()
    }
    var iconPadding: CGFloat { max(0, 4.5 - (Self.hitSize - iconPlate) / 2) }
    var timeFont: CGFloat { 9 + 2 * scale }
    var timeInset: CGFloat { 3 + 2 * scale }
    var actionGap: CGFloat { 3 * scale }
}

struct EditorMediaThumbnail<Content: View>: View {
    var selected = false
    var isFocused = true
    var hovered = false
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let lift = hovered && !reduce && !SpringMotion.reducesMotion
        // Each artwork clips its own pixels before drawing trim handles.
        // Clipping this container would cut off both ears.
        shape.fill(EditorTheme.controlWell)
            .aspectRatio(1.6, contentMode: .fit)
            .overlay { content() }
            .overlay {
                shape.strokeBorder(selected ? (isFocused ? EditorTheme.accent : EditorTheme.chrome(0.22))
                                    : EditorTheme.hairline, lineWidth: selected ? 1.5 : 0.65)
                    .allowsHitTesting(false)
            }
            .offset(y: lift ? -1.5 : 0)
            .shadow(color: .black.opacity(hovered ? 0.11 : 0), radius: hovered ? 4 : 0, y: hovered ? 3 : 0)
            .animation(reduce ? nil : SpringMotion.snappy, value: hovered)
    }
}

/// The same skim path for a recording and an imported movie. The guide
/// tracks the pointer immediately while decoding is quantized and cancellable.
struct EditorMediaSkim: ViewModifier {
    let source: EditorMediaExcerpt?
    let hovered: Bool
    var magnifies = true
    var showsDuration = false
    var loadsFileDuration = true
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.editorIsActive) private var editorIsActive
    @State private var hoverFraction: CGFloat?
    @State private var overEdge = false
    @State private var trim: MediaTrim?
    @State private var frame: NSImage?
    private var fraction: CGFloat? {
        if let trim, let source, source.duration > 0 { return trim.time / source.duration }
        return hoverFraction
    }

    private struct Request: Equatable {
        let path: String
        let step: Int
    }

    private var request: Request? {
        guard (hovered || overEdge || trim != nil), editorIsActive, let fraction, let path = source?.path else { return nil }
        return Request(path: path, step: min(39, Int(fraction * 40)))
    }

    func body(content: Content) -> some View {
        let active = (hovered || overEdge || trim != nil) && editorIsActive
        let bleed: CGFloat = source == nil ? 0 : MediaBinSpacing.columns / 2
        let magnify = active && source == nil && magnifies && !reduce && !SpringMotion.reducesMotion
        content
            .overlay {
                if active, let frame {
                    GeometryReader { g in
                        Image(nsImage: frame).resizable().scaledToFill()
                            .frame(width: g.size.width, height: g.size.height)
                    }.allowsHitTesting(false)
                }
            }
            .scaleEffect(magnify ? 1.043 : 1)
            .animation(SpringMotion.snappy, value: magnify)
            .clipShape(RoundedRectangle(cornerRadius: width < 64 ? 4 : 9, style: .continuous))
            .overlay {
                if active, trim == nil, let fraction {
                    GeometryReader { g in
                        Capsule().fill(.white)
                            .frame(width: 1.5, height: max(1, g.size.height - 10))
                            .shadow(color: .black.opacity(0.5), radius: 1)
                            .offset(x: MediaExcerptScale(width: g.size.width, duration: 1, video: true).x(fraction) - 0.75, y: 5)
                            .transaction { $0.animation = nil }
                    }.allowsHitTesting(false)
                }
            }
            .padding(.horizontal, bleed)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                // Keep the skim frame when moving onto the star or the plus.
                // Only leaving the whole card should bring the poster back.
                guard source != nil, editorIsActive, case let .active(point) = phase else {
                    overEdge = false
                    return
                }
                overEdge = true
                hoverFraction = MediaExcerptScale(width: width, duration: 1, video: true).time(point.x - bleed)
            }
            .padding(.horizontal, -bleed)
            .onChange(of: active) { _, active in
                if !active { hoverFraction = nil; frame = nil }
            }
            .overlay {
                if let source {
                    GeometryReader { g in
                        let scale = MediaExcerptScale(width: g.size.width, duration: source.duration, video: true)
                        EditorMediaRangeHandles(source: source, scale: scale, height: g.size.height,
                                                hovered: active, trim: $trim)
                    }
                }
            }
            .overlay(alignment: width < 104 ? .topLeading : .bottomTrailing) {
                if showsDuration, let source, source.duration > 0 {
                    // Small cards keep the star and timestamp on one line.
                    // During a trim the edge time replaces the duration.
                    let inset = EditorMediaTileMetrics(width: width).timeInset
                    let available = width - (width < 104 ? EditorMediaTileMetrics.hitSize + 2 : 0)
                    let selectedTime = trim?.time ?? source.range.map { $0.upperBound - $0.lowerBound }
                    let label = selectedTime.map { EditorMediaTimeBadge.precise($0, width: width) }
                        ?? EditorMediaTimeBadge.duration(source.duration)
                    EditorMediaTimeBadge(text: label, tileWidth: width)
                        .padding(inset)
                        .frame(maxWidth: max(1, available), alignment: width < 104 ? .leading : .trailing)
                        .allowsHitTesting(false)
                }
            }
            .task(id: source?.path) {
                // A recording supplies the screen track's duration itself.
                guard loadsFileDuration, let source else { return }
                let seconds = await MediaThumbnailCache.shared.duration(for: source.path)
                if !Task.isCancelled { source.loadDuration(seconds) }
            }
            .task(id: request) {
                guard let request else { frame = nil; return }
                let image = await MediaThumbnailCache.shared.videoFrame(path: request.path,
                                                                         fraction: Double(request.step) / 40)
                if !Task.isCancelled { frame = image }
            }
    }
}

struct EditorMediaTimeBadge: View {
    let text: String
    var tileWidth: CGFloat = 150
    var body: some View {
        let metrics = EditorMediaTileMetrics(width: tileWidth)
        Text(verbatim: text)
            .font(.appUI(size: metrics.timeFont, weight: .semibold)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.76)
            .foregroundStyle(.white).padding(.horizontal, metrics.timeInset).frame(height: metrics.timeFont + 5)
            .background(.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .allowsHitTesting(false)
    }

    static func precise(_ seconds: TimeInterval, width: CGFloat) -> String {
        if width >= 104 { return EditorView.transportTimestamp(seconds) }
        return seconds < 10 ? String(format: "%.2f s", seconds) : duration(seconds)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "–:––" }
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// One hover/press treatment for the name-row plus and the actions over
/// artwork. Only the visible plate responds, its hit rectangle stays fixed.
private struct MediaActionStyle: ButtonStyle {
    let corner: CGFloat
    let accent: Bool
    var overArtwork = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(label: configuration.label, pressed: configuration.isPressed,
                corner: corner, accent: accent, overArtwork: overArtwork)
    }

    private struct Surface: View {
        let label: ButtonStyleConfiguration.Label
        let pressed: Bool
        let corner: CGFloat
        let accent: Bool
        let overArtwork: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.pixelLength) private var pixelLength
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hot = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            let ink = accent ? EditorTheme.onAccentFill : overArtwork ? .white : EditorTheme.bodyText
            let isDown = pressed && !reduceMotion && !SpringMotion.reducesMotion
            label
                .foregroundStyle(ink)
                .background(accent ? EditorTheme.accent : overArtwork ? Color.black.opacity(0.66) : .clear, in: shape)
                .overlay {
                    shape.fill(ink.opacity(pressed ? 0.17 : hot ? 0.085 : 0))
                    if overArtwork {
                        shape.strokeBorder(.white.opacity(accent ? 0.94 : 0.35), lineWidth: pixelLength)
                    }
                }
                .shadow(color: .black.opacity(overArtwork ? 0.17 : 0), radius: 1, y: 0.5)
                .opacity(enabled ? (pressed ? 0.91 : accent || overArtwork ? 1 : 0.68) : 0.35)
                .scaleEffect(isDown ? (accent ? 0.977 : 0.947) : 1)
                .frame(minWidth: EditorMediaTileMetrics.hitSize, minHeight: EditorMediaTileMetrics.hitSize)
                .contentShape(Rectangle())
                .appKeyboardFocus(in: shape)
                .onHover { hot = $0 }
                .animation(SpringMotion.fade, value: hot)
                .animation(SpringMotion.fade, value: accent)
                .animation(pressed ? SpringMotion.contact : SpringMotion.snappy, value: pressed)
        }
    }
}

struct MediaInsertButton: View {
    let hovered: Bool
    var label = "添加到播放头"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            AppLineIcon(kind: .plus, size: 14).frame(width: 23, height: 23)
        }
        .buttonStyle(MediaActionStyle(corner: 7, accent: hovered))
        .accessibilityLabel(appLocalized(label))
        .help(appLocalized(label))
    }
}

struct EditorMediaCardActions: View {
    struct Item: Identifiable {
        let id: String
        let symbol: AppLineIcon.Kind
        let help: String
        var selected = false
        let action: () -> Void
    }

    let items: [Item]
    /// A list row has no tile-width constraint.
    var tileWidth: CGFloat?

    var body: some View {
        let sizes = EditorMediaTileMetrics(width: tileWidth ?? 150)
        let side = sizes.iconPlate
        HStack(spacing: sizes.actionGap) {
            ForEach(items) { item in
                Button(action: item.action) {
                    AppLineIcon(kind: item.symbol, size: sizes.symbolSize(for: item.symbol))
                        .frame(width: side, height: side)
                }
                .buttonStyle(MediaActionStyle(corner: side * 0.31,
                                             accent: item.selected || item.symbol == .plus,
                                             overArtwork: tileWidth != nil))
                .help(appLocalized(item.help))
                .accessibilityLabel(appLocalized(item.help))
                .accessibilityAddTraits(item.selected ? .isSelected : [])
                .transition(.opacity)
            }
        }
        .padding([.trailing, .top], tileWidth == nil ? 0 : sizes.iconPadding)
    }
}

/// What the monitor shows instead of the programme. Clicking an item in the
/// bin previews that one file; the programme comes back from the notice's own
/// way out, from the next click on the timeline, or when the bin selection
/// goes. State only: the monitor renders it through
/// `EditorAssetMonitorOverlay`, which the editor stage puts over the canvas.
@MainActor
final class EditorAssetMonitor: ObservableObject {
    static let shared = EditorAssetMonitor()

    struct Previewing: Equatable {
        let asset: MediaAsset
        /// Absolute, so a library file and a project asset preview alike.
        let path: String
        var audioOrigin: EditorMediaDrag.AudioOrigin = .project
        var recording: RecordingSource? = nil
        var audio: AudioStyle? = nil
        var camera: CameraStyle? = nil
    }

    @Published private(set) var previewing: Previewing?
    /// The transport behind the preview. A separate object so a time tick
    /// redraws the transport row and not the picture.
    let playback = EditorAssetPreviewPlayback()
    var isPreviewing: Bool { previewing != nil }

    func preview(_ asset: MediaAsset, at path: String, audio: EditorMediaExcerpt? = nil,
                 audioOrigin: EditorMediaDrag.AudioOrigin = .project, video: EditorMediaExcerpt? = nil) {
        let next = Previewing(asset: asset, path: path, audioOrigin: audioOrigin)
        guard previewing != next || playback.mediaSource !== (audio ?? video) else { return }
        let continueListening = audio?.isPlaying == true
        previewing = next
        playback.load(kind: asset.kind, path: path, name: asset.name, audio: audio, video: video)
        if continueListening { playback.audition(from: nil) }
    }

    func previewRecording(_ source: RecordingSource, name: String, audio: AudioStyle, camera: CameraStyle, video: EditorMediaExcerpt? = nil) {
        guard let url = RecordingSourcePresentation.url(source) else { return }
        let next = Previewing(asset: MediaAsset(id: source.id, path: url.path, kind: .video, name: name),
            path: url.path, recording: source, audio: audio, camera: camera)
        guard previewing != next || playback.mediaSource !== video else { return }
        previewing = next
        playback.loadRecording(source, audio: audio, camera: camera, video: video)
    }

    /// Back to the edit. Safe to call from anywhere, including on every click
    /// on the timeline, and cheap when nothing is being previewed.
    func returnToProgramme() {
        guard previewing != nil else { return }
        MediaAudition.shared.stop()
        playback.unload()
        previewing = nil
    }

    /// The span of `path` the bin should add, or nil for the whole file. The
    /// marks describe the preview session, so they only answer for the file
    /// that is in the monitor right now.
    func sourceRange(forPath path: String) -> ClosedRange<TimeInterval>? {
        guard previewing?.path == path else { return nil }
        return playback.markedRange
    }
}

/// Playback for the one file in the monitor. A preview opens parked on its
/// first frame: the bin is a browser, and picking a two-hour recording out of
/// it must not start a loop the viewer then has to chase. Video and audio run
/// on an AVPlayer, an HTML motion on a frame clock, and both answer the same
/// transport. The in/out marks live here too — they describe this preview
/// session and never the project, so nothing about them is saved or undoable.
@MainActor
final class EditorAssetPreviewPlayback: ObservableObject {
    private let audioSeek = EditorAudioSeek()
    private(set) var mediaSource: EditorMediaExcerpt?
    var audioSource: EditorMediaExcerpt? { kind == .audio ? mediaSource : nil }
    @Published private(set) var time: TimeInterval = 0 {
        didSet { audioSource?.position = time }
    }
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isPlaying = false {
        didSet { audioSource?.isPlaying = isPlaying }
    }
    @Published private(set) var markIn: TimeInterval?
    @Published private(set) var markOut: TimeInterval?
    /// Off by default: one pass, then the file stays where it stopped.
    @Published var loops = false
    /// The rendered frame of an HTML motion; nil for every other kind.
    @Published private(set) var motionFrame: NSImage?

    private(set) var player: AVPlayer?
    private(set) var cameraPlayer: AVPlayer?
    private(set) var recordingScreenSize = CGSize(width: 1920, height: 1080)
    private(set) var recordingCameraSize: CGSize?
    private(set) var recordingCameraCrop = NormalizedCrop.full
    @Published private(set) var recordingCameraStyle: CameraStyle?
    @Published private(set) var loadError: String?
    @Published private(set) var kind: MediaAssetKind?
    private var path = ""
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var clock: Task<Void, Never>?
    private var motionRender: Task<Void, Never>?
    private var motionScene: FrameAnimationScene?
    private var loader: Task<Void, Never>?
    private var readinessObservers: [NSKeyValueObservation] = []

    /// A still has no length, so it gets no transport.
    var hasTransport: Bool { kind != nil && kind != .image }

    func loadRecording(_ source: RecordingSource, audio: AudioStyle, camera: CameraStyle, video: EditorMediaExcerpt? = nil) {
        unload()
        kind = .video
        mediaSource = video
        path = ProjectFiles.resolve(source.media.screen.relativePath)
        let loadingPath = path
        MediaAudition.shared.stop()
        loader = Task { [weak self] in
            do {
                let result = try await EditorRecordingAssetPreview.load(source, audio: audio)
                try Task.checkCancellation()
                guard !Task.isCancelled, let self, self.path == loadingPath else { return }
                recordingScreenSize = result.screenSize
                recordingCameraSize = result.cameraSize
                recordingCameraCrop = result.cameraCrop
                cameraPlayer = result.camera.map { Self.makePlayer($0, muted: true) }
                installPlayer(result.item)
                duration = result.duration
                mediaSource?.loadDuration(duration)
                syncMediaRange()
                recordingCameraStyle = camera
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, let self, self.path == loadingPath else { return }
                loadError = appErrorDescription(error)
            }
        }
    }

    private func installPlayer(_ item: AVPlayerItem) {
        let player = Self.makePlayer(item)
        self.player = player
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main
        ) { [weak self] current in
            MainActor.assumeIsolated { self?.advanced(to: current.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reachedEnd() }
        }
    }

    private static func makePlayer(_ item: AVPlayerItem, muted: Bool = false) -> AVPlayer {
        let player = AVPlayer(playerItem: item)
        // Host-clock synchronized starts reject AVPlayer's automatic waiting
        // mode. The programme transport uses the same configuration.
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = muted
        player.actionAtItemEnd = .pause
        return player
    }

    /// The marked span, or nil when nothing usable is marked. One mark is
    /// enough: an in point runs to the end, an out point from the start.
    var markedRange: ClosedRange<TimeInterval>? {
        guard duration > 0, markIn != nil || markOut != nil else { return nil }
        let start = min(max(markIn ?? 0, 0), duration)
        let end = min(max(markOut ?? duration, start), duration)
        guard end - start >= 0.05 - 1e-8 else { return nil }
        return start...end
    }

    func load(kind: MediaAssetKind, path: String, name: String, audio: EditorMediaExcerpt? = nil, video: EditorMediaExcerpt? = nil) {
        unload()
        self.kind = kind
        self.path = path
        // One sound at a time: the bin's audition and the monitor would
        // otherwise play over each other.
        MediaAudition.shared.stop()
        switch kind {
        case .video, .audio:
            let url = URL(fileURLWithPath: path)
            let item = AVPlayerItem(url: url)
            installPlayer(item)
            mediaSource = kind == .audio ? audio : video
            if let mediaSource {
                if kind == .audio { player?.automaticallyWaitsToMinimizeStalling = true }
                duration = mediaSource.duration
                syncMediaRange()
            }
            // The real length of the file, so a long recording shows how long
            // it is and the bar can be dragged across all of it.
            loader = Task { [weak self] in
                let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                guard !Task.isCancelled, let self, self.path == path else { return }
                guard seconds.isFinite, seconds > 0 else {
                    pause()
                    loadError = appLocalized("无法读取素材时长")
                    return
                }
                let waiting = duration <= 0
                duration = seconds
                if let mediaSource {
                    mediaSource.loadDuration(seconds)
                    if waiting { syncMediaRange() }
                }
            }
        case .animation:
            motionScene = MediaThumbnailCache.motionScene(
                for: MediaAsset(path: path, kind: .animation, name: name), at: 0)
            let declared = HTMLMotion.declaredDuration(path: path) ?? 3
            duration = max(declared.isFinite ? declared : 3, 0.2)
            renderMotion()
        case .image:
            break
        }
    }

    func unload() {
        audioSeek.cancel()
        audioSource?.isPlaying = false
        mediaSource = nil
        loader?.cancel(); loader = nil
        readinessObservers.removeAll()
        clock?.cancel(); clock = nil
        motionRender?.cancel(); motionRender = nil
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        cameraPlayer?.pause()
        cameraPlayer = nil
        recordingCameraStyle = nil
        recordingCameraSize = nil
        loadError = nil
        motionScene = nil
        motionFrame = nil
        kind = nil
        path = ""
        time = 0
        duration = 0
        isPlaying = false
        markIn = nil
        markOut = nil
        loops = false
    }

    private var playRange: ClosedRange<Double>? {
        if let audioSource { return audioSource.playbackRange }
        return markedRange
    }

    /// Shelf clicks and the large waveform use the same player while
    /// monitoring this file, including the first click while loading.
    func audition(from point: Double?) {
        guard let audioSource, loadError == nil else { return }
        if point == nil && isPlaying { pause(); return }
        let target = audioSource.start(at: point)
        guard duration > 0 else {
            audioSource.position = target
            isPlaying = true
            return
        }
        time = target
        play()
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard hasTransport, duration > 0 else { return }
        MediaAudition.shared.stop()
        let start = playRange?.lowerBound ?? 0
        let end = playRange?.upperBound ?? duration
        // Playing from the end, or from outside the marked span, starts again
        // at the top of what is going to be added.
        if let audioSource {
            isPlaying = true
            seek(to: audioSource.start(at: nil))
            return
        }
        if time >= end - 0.01 || time < start - 0.01 { seek(to: start) }
        isPlaying = true
        if player != nil { startWhenReady() } else { startClock() }
    }

    /// Prepare both tracks before starting either. The .initial callbacks run
    /// through the main actor, closing the race with observer registration.
    /// A pause, switch of source, or dismissal cancels the pending start.
    private func startWhenReady() {
        guard isPlaying, let player else { return }
        let players = [player, cameraPlayer].compactMap { $0 }
        if let failed = players.first(where: { $0.status == .failed || $0.currentItem?.status == .failed }) {
            pause()
            loadError = (failed.error ?? failed.currentItem?.error).map(appErrorDescription)
                ?? appLocalized("无法播放素材")
            return
        }
        guard players.allSatisfy(\.readyForHostClock) else {
            guard readinessObservers.isEmpty else { return }
            let retry: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in
                    guard let self, !self.readinessObservers.isEmpty else { return }
                    self.startWhenReady()
                }
            }
            for track in players {
                readinessObservers.append(track.observe(\.status, options: [.initial, .new]) { _, _ in retry() })
                if let item = track.currentItem {
                    readinessObservers.append(item.observe(\.status, options: [.initial, .new]) { _, _ in retry() })
                }
            }
            return
        }
        readinessObservers.removeAll()
        let hostTime = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 0.05, preferredTimescale: 60000)
        let itemTime = CMTime(seconds: time, preferredTimescale: 60000)
        for track in players where !track.playAligned(1, time: itemTime, host: hostTime) {
            pause()
            loadError = appLocalized("无法播放素材")
            break
        }
    }

    func pause() {
        readinessObservers.removeAll()
        if let audioSource, isPlaying, !audioSeek.pending, let seconds = player?.currentTime().seconds, seconds.isFinite {
            time = min(seconds, audioSource.listeningBounds.upperBound)
        }
        audioSeek.cancel()
        isPlaying = false
        player?.pause()
        if audioSource != nil { player?.currentItem?.forwardPlaybackEndTime = .invalid }
        cameraPlayer?.pause()
        clock?.cancel(); clock = nil
    }

    func seek(to target: TimeInterval) {
        guard hasTransport else { return }
        let clamped = min(max(target, 0), max(duration, 0))
        time = clamped
        if let player, audioSource != nil {
            audioSeek.start(player, at: clamped, until: playRange?.upperBound, play: isPlaying) { [weak self] in
                self?.pause()
                self?.loadError = appLocalized("无法播放素材")
            }
        } else if let player {
            player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
            cameraPlayer?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            renderMotion()
        }
    }

    /// Marks are set at the playhead, as an editor expects. An out point at
    /// or before the in point drops the in point rather than leaving a span
    /// that cannot be added.
    func markInHere() {
        markIn = time
        if let out = markOut, out <= time { markOut = nil }
        updateMediaMarks()
    }

    func markOutHere() {
        markOut = time
        if let start = markIn, start >= time { markIn = nil }
        updateMediaMarks()
    }

    func clearMarks() {
        markIn = nil
        markOut = nil
        updateMediaMarks()
    }

    private func updateMediaMarks() {
        mediaSource?.setRange(markedRange)
        guard let audioSource, isPlaying else { return }
        if audioSeek.pending {
            seek(to: time)
        } else if let end = audioSource.range?.upperBound, time >= end {
            reachedEnd()
        } else {
            player?.currentItem?.forwardPlaybackEndTime = audioSource.range.map {
                CMTime(seconds: $0.upperBound, preferredTimescale: 48_000)
            } ?? .invalid
        }
    }

    /// The bin handles and the monitor's I/O shortcuts edit the same span.
    func syncMediaRange() {
        guard let mediaSource, duration > 0 else { return }
        markIn = mediaSource.range?.lowerBound
        markOut = mediaSource.range?.upperBound
        seek(to: audioSource?.position ?? mediaSource.bounds.lowerBound)
    }

    private func advanced(to seconds: TimeInterval) {
        guard readinessObservers.isEmpty, seconds.isFinite else { return }
        if audioSource != nil {
            guard isPlaying, !audioSeek.pending, duration > 0,
                  let now = player?.currentTime().seconds, now.isFinite else { return }
            time = min(max(now, 0), duration)
            if let end = playRange?.upperBound, time >= end { reachedEnd() }
            return
        }
        time = min(max(seconds, 0), max(duration, seconds))
        guard isPlaying, let end = markedRange?.upperBound, time >= end - 0.01 else { return }
        reachedEnd()
    }

    /// The end of the file, or of the marked span: one pass and stop, unless
    /// the viewer asked for a loop.
    private func reachedEnd() {
        if audioSource != nil && (!isPlaying || audioSeek.pending) { return }
        guard loops else {
            pause()
            if let audioSource {
                audioSource.rewind()
                seek(to: audioSource.position)
            }
            return
        }
        if let audioSource { time = audioSource.listeningBounds.lowerBound }
        else { seek(to: markedRange?.lowerBound ?? 0) }
        play()
    }

    /// An HTML motion has no player: a 30 fps clock carries the time and the
    /// renderer draws whatever frame that time lands on.
    private func startClock() {
        clock?.cancel()
        clock = Task { @MainActor [weak self] in
            let timer = ContinuousClock()
            var previous = timer.now
            while !Task.isCancelled {
                try? await timer.sleep(until: previous.advanced(by: .seconds(1.0 / 30)))
                guard let self, !Task.isCancelled, isPlaying else { return }
                let end = markedRange?.upperBound ?? duration
                let now = timer.now
                let delta = previous.duration(to: now).components
                previous = now
                let next = time + Double(delta.seconds) + Double(delta.attoseconds) / 1e18
                guard next < end else {
                    time = end
                    renderMotion()
                    reachedEnd()
                    return
                }
                time = next
                renderMotion()
            }
        }
    }

    /// Keep a single in-flight snapshot. Cancelling at every tick can starve
    /// the preview entirely when WebKit needs more than one frame interval.
    private func renderMotion() {
        guard var scene = motionScene, motionRender == nil else { return }
        let requested = time
        scene.localTime = requested
        motionRender = Task { @MainActor [weak self] in
            let frame = await AnimationFrames.image(
                for: scene, frameRate: 30, pixelSize: CGSize(width: 960, height: 600), projectURL: nil)
            guard !Task.isCancelled else { return }
            let rendered = await Task.detached(priority: .userInitiated) {
                frame.flatMap { MediaThumbnailCache.nsImage(from: $0) }
            }.value
            guard !Task.isCancelled, let self else { return }
            motionRender = nil
            // Paused scrubbing should never flash an obsolete position.
            if let rendered, isPlaying || requested == time { motionFrame = rendered }
            if requested != time { renderMotion() }
        }
    }
}

/// The bin's preview, filling the monitor: the file plays as itself and
/// nothing is drawn over it. The monitor's own bar underneath says what is
/// being previewed and carries the transport and the way back, so auditioning
/// a file never raises a second window of controls over the picture. Nothing
/// of the edit is rendered here, so a preview can never be mistaken for the
/// programme.
struct EditorAssetMonitorOverlay: View {
    @ObservedObject private var monitor = EditorAssetMonitor.shared

    var body: some View {
        if let previewing = monitor.previewing {
            ZStack {
                Color.black
                EditorAssetMonitorContent(previewing: previewing, playback: monitor.playback)
                    .id(previewing.path)
            }
            .transition(.opacity)
            .animation(SpringMotion.fade, value: previewing)
        }
    }
}

/// Both the capture review and the asset monitor render the full source
/// clocks with the same camera framing, mirroring and content crop.
struct RecordingSourcePicture: View {
    let playback: EditorAssetPreviewPlayback
    let style: CameraStyle

    var body: some View {
        GeometryReader { geometry in
            let screen = playback.recordingScreenSize
            let scale = min(geometry.size.width / max(screen.width, 1), geometry.size.height / max(screen.height, 1))
            let size = CGSize(width: screen.width * scale, height: screen.height * scale)
            let camera = playback.recordingCameraSize ?? CGSize(width: 4, height: 3)
            let crop = playback.recordingCameraCrop
            let sample = CameraMotionTrack([]).sample(at: 0, base: CameraMotionState(base: style),
                cameraAspectRatio: camera.width * crop.width / max(camera.height * crop.height, 1), canvasAspectRatio: size.width / max(size.height, 1))
            let scene = CompositionSceneEvaluator.evaluateCamera(style: style, motion: sample, screenZoomScale: 1,
                canvasWidth: size.width, canvasHeight: size.height, styleScale: scale)
            ZStack(alignment: .topLeading) {
                EditorAssetPlayerLayer(player: playback.player).frame(width: size.width, height: size.height)
                if playback.cameraPlayer != nil, !style.isHidden {
                    recordingCamera(camera, crop: crop, style: style, rect: scene.rect)
                        .scaleEffect(x: style.isMirrored ? -1 : 1, y: 1)
                        .clipShape(RoundedRectangle(cornerRadius: scene.cornerRadius))
                        .overlay(RoundedRectangle(cornerRadius: scene.cornerRadius).strokeBorder(.white, lineWidth: scene.borderWidth))
                        .offset(x: scene.rect.x, y: scene.rect.y)
                }
            }
            .frame(width: size.width, height: size.height).clipped()
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    @ViewBuilder
    private func recordingCamera(_ size: CGSize, crop: NormalizedCrop, style: CameraStyle, rect: CompositionRect) -> some View {
        if let fill = CameraContentFill.layout(sourceWidth: size.width * crop.width, sourceHeight: size.height * crop.height,
            target: CompositionRect(x: 0, y: 0, width: rect.width, height: rect.height),
            focus: style.contentPosition, contentScale: style.contentScale) {
            let scale = rect.width / fill.visibleSource.width
            EditorAssetPlayerLayer(player: playback.cameraPlayer)
                .frame(width: size.width * scale, height: size.height * scale)
                .offset(x: -(crop.x * size.width + fill.visibleSource.x) * scale,
                        y: -(crop.y * size.height + fill.visibleSource.y) * scale)
                .frame(width: rect.width, height: rect.height, alignment: .topLeading).clipped()
        }
    }
}

struct EditorAssetMonitorContent: View {
    let previewing: EditorAssetMonitor.Previewing
    @ObservedObject var playback: EditorAssetPreviewPlayback
    @State private var image: NSImage?
    @State private var waveform: [Double] = []

    private var url: URL { URL(fileURLWithPath: previewing.path) }

    var body: some View {
        Group {
            switch previewing.asset.kind {
            case .video:
                if let error = playback.loadError {
                    Text(error).foregroundStyle(.white).padding()
                } else if let style = playback.recordingCameraStyle {
                    RecordingSourcePicture(playback: playback, style: style)
                } else { EditorAssetPlayerLayer(player: playback.player) }
            case .image:
                if let image { picture(image) } else { missing }
            case .animation:
                // The first frame arrives from the renderer a moment later;
                // the black stage is the right thing to show until it does.
                if let frame = playback.motionFrame { picture(frame) } else { Color.clear }
            case .audio:
                if let error = playback.loadError {
                    Text(error).foregroundStyle(.white).padding()
                } else if let source = playback.audioSource {
                    EditorMonitoredAudio(previewing: previewing, source: source, playback: playback)
                } else { EditorAssetAudioStage(samples: waveform, playback: playback) }
            }
        }
        .task(id: previewing.path) {
            switch previewing.asset.kind {
            case .image:
                let imageURL = url
                let decoded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                    if let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
                       let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                           kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceThumbnailMaxPixelSize: 2560,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                       ] as CFDictionary) {
                        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                    return NSImage(contentsOf: imageURL)
                }.value
                if !Task.isCancelled {
                    image = decoded
                }
            case .audio where playback.audioSource == nil:
                waveform = await MediaThumbnailCache.shared.waveform(
                    for: MediaAsset(path: previewing.path, kind: .audio, name: previewing.asset.name))
            case .video, .animation, .audio:
                break
            }
        }
    }

    private func picture(_ image: NSImage) -> some View {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
    }

    private var missing: some View {
        Text(appLocalized("无法预览这个素材")).font(.appUI(size: 13)).foregroundStyle(EditorTheme.secondaryText)
    }
}

/// Give long files the full monitor width for the same range handles.
private struct EditorMonitoredAudio: View {
    let previewing: EditorAssetMonitor.Previewing
    let source: EditorMediaExcerpt
    let playback: EditorAssetPreviewPlayback
    @State private var hovered = false
    @State private var hint: Double?

    var body: some View {
        EditorAudioWaveform(source: source, title: previewing.asset.displayName, hovered: hovered,
                            audition: playback.audition, provider: {
            let item = previewing.audioOrigin.item(previewing.asset, range: source.range)
            return EditorMediaDrag.provider(for: item, isAudio: true)
        }, hint: $hint)
        .frame(height: 132)
        .onHover { hovered = $0 }
        .overlay(alignment: .bottom) {
            if let hint, !source.isPlaying {
                Text(verbatim: EditorView.transportTimestamp(hint))
                    .font(EditorTypography.caption).monospacedDigit().foregroundStyle(.white)
                    .offset(y: 22).allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 40)
        .environment(\.colorScheme, .dark)
    }
}

/// Standalone exported audio has its own transport and no editable excerpt.
private struct EditorAssetAudioStage: View {
    let samples: [Double]
    @ObservedObject var playback: EditorAssetPreviewPlayback

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let position = { (time: TimeInterval) -> CGFloat in
                playback.duration > 0 ? width * CGFloat(min(max(time / playback.duration, 0), 1)) : 0
            }
            ZStack(alignment: .leading) {
                WaveformBars(samples: samples)
                if let range = playback.markedRange {
                    Rectangle().fill(EditorTheme.accent.opacity(0.18))
                        .frame(width: max(position(range.upperBound) - position(range.lowerBound), 1))
                        .offset(x: position(range.lowerBound))
                }
                Rectangle().fill(EditorTheme.accent).frame(width: 1.5)
                    .offset(x: position(playback.time))
            }
        }
        .frame(height: 132)
        .padding(.horizontal, 40)
    }
}

/// An AVPlayerLayer in a plain NSView. AVKit's SwiftUI `VideoPlayer` aborts
/// inside `_swift_initClassMetadataImpl` while its own generic metadata is
/// built, which killed the app on the first preview, and the preview needs
/// none of its chrome: the transport underneath is the editor's own.
struct EditorAssetPlayerLayer: NSViewRepresentable {
    let player: AVPlayer?
    var overThumbnail = false

    func makeNSView(context: Context) -> EditorAssetPlayerNSView {
        let view = EditorAssetPlayerNSView()
        if overThumbnail { view.revealOnFirstFrame() }
        return view
    }

    func updateNSView(_ view: EditorAssetPlayerNSView, context: Context) {
        view.player = player
    }

    static func dismantleNSView(_ view: EditorAssetPlayerNSView, coordinator: Void) {
        view.player = nil
    }
}

@MainActor
final class EditorAssetPlayerNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var readiness: NSKeyValueObservation?

    // A playable item may still be waiting for its first decoded frame.
    // Keep the poster underneath visible until the layer can present it.
    func revealOnFirstFrame() {
        playerLayer.opacity = 0
        playerLayer.backgroundColor = NSColor.black.cgColor
        readiness = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateReadiness() }
        }
    }

    private func updateReadiness() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = player != nil && playerLayer.isReadyForDisplay ? 1 : 0
        CATransaction.commit()
    }

    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            guard playerLayer.player !== newValue else { return }
            playerLayer.player = newValue
            if readiness != nil { updateReadiness() }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        playerLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull()]
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

/// The transport bar's quiet text button, drawn exactly as the monitor bar
/// draws its own. A preview borrows that bar rather than bringing its own, so
/// its buttons must be the same object.
struct EditorAssetPreviewBarButton: View {
    let title: String
    let help: String
    var shortcut: KeyEquivalent?
    let action: () -> Void

    var body: some View {
        if let shortcut {
            button.keyboardShortcut(shortcut, modifiers: [])
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) {
            EditorMonitorBarButtonSurface(accessibilityTitle: title) {
                Text(appLocalized(title)).font(.appUI(size: 13, weight: .medium))
            }
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
        .help(appLocalized(help))
    }
}

/// What is in the monitor, named in the bar's left group — the one place a
/// preview says it is a preview, where the canvas controls would otherwise be.
private struct EditorAssetPreviewBarLeading: View {
    let previewing: EditorAssetMonitor.Previewing

    var body: some View {
        HStack(spacing: 6) {
            AppLineIcon(kind: .eye, size: 14).foregroundStyle(EditorTheme.secondaryText)
            Text(String(format: appLocalized("正在预览：%@"), previewing.asset.displayName))
                .font(.appUI(size: 13, weight: .medium))
                .foregroundStyle(EditorTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(.horizontal, 7)
        .frame(height: 30)
        .accessibilityElement(children: .combine)
    }
}

/// The preview's transport, in the bar's centre group: the same play disc as
/// the programme, with the in and out marks standing where the frame steps do
/// — the picture is a file being auditioned, not a cut being trimmed.
private struct EditorAssetPreviewBarCenter: View {
    @ObservedObject var playback: EditorAssetPreviewPlayback
    let playKey: String

    var body: some View {
        HStack(spacing: 6) {
            EditorAssetPreviewBarButton(title: "入点", help: "设为入点（I）") { playback.markInHere() }
            Button { playback.toggle() } label: {
                AppLineIcon(kind: playback.isPlaying ? .pause : .play, size: 18)
                    .foregroundStyle(EditorTheme.panelSurface)
                    .frame(width: 36, height: 36)
                    .background(EditorTheme.primaryText, in: Circle())
            }
            .buttonStyle(EditorMonitorPlayButtonStyle())
            .disabled(playback.duration <= 0)
            .help(String(format: appLocalized(playback.isPlaying ? "暂停（%@）" : "播放（%@）"), playKey))
            .accessibilityLabel(appLocalized(playback.isPlaying ? "暂停" : "播放"))
            EditorAssetPreviewBarButton(title: "出点", help: "设为出点（O）") { playback.markOutHere() }
        }
    }
}

/// A preview borrows the same clock, playback and tool positions as the edit.
/// Keep the file name flexible and the sole Escape target visible at all sizes.
struct EditorAssetPreviewControls: View {
    let previewing: EditorAssetMonitor.Previewing
    @ObservedObject var playback: EditorAssetPreviewPlayback
    let playKey: String
    let width: CGFloat
    let stacked: Bool
    let onReturn: () -> Void

    var body: some View {
        VStack(spacing: EditorCanvasBarMetrics.gap) {
            if playback.hasTransport {
                EditorMonitorBarLayout(width: width) {
                    HStack(spacing: 6) {
                        clock
                        if !stacked {
                            EditorToolbarDivider()
                            name.frame(maxWidth: max(100, width / 2 - 270))
                        }
                    }
                    EditorAssetPreviewBarCenter(playback: playback, playKey: playKey)
                    HStack(spacing: 6) {
                        repeatButton
                        if !stacked { actions }
                    }
                }
            }
            if stacked || !playback.hasTransport {
                HStack(spacing: 6) {
                    name
                    Spacer(minLength: 0)
                    actions.fixedSize()
                }
                .frame(width: width, height: EditorCanvasBarMetrics.tools)
            }
        }
    }

    private var name: some View {
        EditorAssetPreviewBarLeading(previewing: previewing)
            .help(previewing.asset.displayName)
    }

    private var clock: some View {
        HStack(spacing: 4) {
            Text(EditorView.transportTimestamp(playback.time))
                .foregroundStyle(EditorTheme.primaryText)
            if width >= 500 {
                Text("/ " + EditorView.transportTimestamp(playback.duration))
                    .foregroundStyle(EditorTheme.secondaryText)
            }
        }
        .font(.system(size: 14, weight: .medium, design: .monospaced))
        .fixedSize()
    }

    private var repeatButton: some View {
        Button { playback.loops.toggle() } label: {
            EditorMonitorBarButtonSurface(accessibilityTitle: "循环播放", isActive: playback.loops, iconOnly: true) {
                AppLineIcon(kind: .repeatPlayback, size: 16)
                    .foregroundStyle(playback.loops ? EditorTheme.focus : EditorTheme.bodyText)
            }
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 8, showsHover: false))
        .help(appLocalized("循环播放"))
        .accessibilityAddTraits(playback.loops ? .isSelected : [])
    }

    private var actions: some View {
        HStack(spacing: 4) {
            if let range = playback.markedRange {
                let time = EditorView.transportTimestamp(range.upperBound - range.lowerBound)
                let label = String(format: appLocalized("选区 %@"), time)
                Text(width < 500 ? time : label)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(EditorTheme.focus)
                    .accessibilityLabel(label)
                Button { playback.clearMarks() } label: {
                    AppLineIcon(kind: .close, size: 13)
                        .frame(width: 26, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.editorToolbarPress)
                .help(appLocalized("清除入出点"))
                .accessibilityLabel(appLocalized("清除入出点"))
                EditorToolbarDivider()
            }
            EditorAssetPreviewBarButton(title: "返回成片",
                                        help: "返回成片（Esc，或点击画布外的空白处、时间线）",
                                        shortcut: .escape, action: onReturn)
        }
    }
}

/// The preview's progress line, in the monitor's own progress row: the same
/// 3 pt as the programme's, with the marked span raised behind it so the part
/// that will be added is plain to see, and draggable anywhere along its
/// height. A still has no length, so it gets no line.
struct EditorAssetPreviewProgress: View {
    @ObservedObject var playback: EditorAssetPreviewPlayback

    var body: some View {
        if playback.hasTransport { line }
    }

    private var line: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let duration = max(playback.duration, 0)
            let position = { (time: TimeInterval) -> CGFloat in
                duration > 0 ? width * CGFloat(min(max(time / duration, 0), 1)) : 0
            }
            ZStack(alignment: .leading) {
                Capsule().fill(EditorTheme.chrome(0.14)).frame(height: 3)
                if let range = playback.markedRange {
                    Capsule().fill(EditorTheme.accent.opacity(0.3))
                        .frame(width: max(position(range.upperBound) - position(range.lowerBound), 2), height: 9)
                        .offset(x: position(range.lowerBound))
                }
                Capsule().fill(EditorTheme.accent).frame(width: position(playback.time), height: 3)
                if let mark = playback.markIn { tick(at: position(mark)) }
                if let mark = playback.markOut { tick(at: position(mark)) }
                Circle().fill(.white)
                    .frame(width: 9, height: 9)
                    .shadow(color: .black.opacity(0.3), radius: 1, y: 0.5)
                    .offset(x: position(playback.time) - 4.5)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        playback.seek(to: duration * Double(min(max(value.location.x / width, 0), 1)))
                    }
            )
        }
        .frame(height: EditorCanvasBarMetrics.progressHitHeight)
        .help(appLocalized("拖动定位"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(appLocalized("播放位置"))
        .accessibilityValue(ExportStatus.durationText(playback.time))
        .accessibilityAdjustableAction { direction in
            playback.seek(to: playback.time + (direction == .increment ? 1 : -1))
        }
    }

    private func tick(at x: CGFloat) -> some View {
        Capsule().fill(.white.opacity(0.9)).frame(width: 2, height: 11).offset(x: x - 1)
    }
}
