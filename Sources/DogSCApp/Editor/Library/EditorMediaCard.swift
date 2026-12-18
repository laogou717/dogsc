import AVFoundation
import AppKit
import ImageIO
import RecorderCore
import SwiftUI

/// The thumbnail owns its height. Overlay controls never stretch a grid row.
struct EditorMediaThumbnail<Content: View>: View {
    var selected = false
    /// A bin that no longer has focus keeps its selection, the way a list
    /// does, but stops wearing the accent: an accent ring on a card the
    /// keyboard no longer talks to reads as "this is what you are editing".
    var isFocused = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        Rectangle().fill(EditorTheme.controlWell)
            .aspectRatio(1.6, contentMode: .fit)
            .overlay { content() }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? (isFocused ? EditorTheme.accent : EditorTheme.chrome(0.22)) : .clear,
                                  lineWidth: 1.5)
            }
    }
}

struct EditorMediaTimeBadge: View {
    let text: String
    var body: some View {
        Text(verbatim: text)
            .font(.appUI(size: 11, weight: .semibold)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.76)
            .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "–:––" }
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Shared quick actions for recordings and ordinary library assets.
struct EditorMediaCornerButton: View {
    let symbol: String
    let help: String
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            EditorSymbol(symbol, size: 9)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: EditorMediaCardActions.size, height: EditorMediaCardActions.size)
                .background(RoundedRectangle(cornerRadius: EditorInterfaceRadius.control, style: .continuous)
                    .fill(.black.opacity(0.6)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(appLocalized(help))
        .accessibilityLabel(appLocalized(help))
    }
}

/// In the grid placement is always visible beside the name, leaving the
/// frame unobstructed for scrubbing. List rows keep their compact actions.
struct MediaInsertButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            AppLineIcon(kind: .plus, size: 14)
                .foregroundStyle(hovered ? EditorTheme.focus : EditorTheme.secondaryText)
                .frame(width: 20, height: 20)
                .background(hovered ? EditorTheme.selectionWash : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(EditorToolbarPressButtonStyle(cornerRadius: 6, showsHover: false))
        .onHover { value in withAnimation(SpringMotion.fade) { hovered = value } }
        .accessibilityLabel(appLocalized("添加到播放头"))
        .help(appLocalized("添加到播放头"))
    }
}

/// The one row of quick actions a media card carries: add at the playhead,
/// audition, favourite. Removing is not among them — it is Delete and the
/// context menu — and a tile squeezed to its minimum width keeps the actions
/// that fit instead of spilling them past its edge.
struct EditorMediaCardActions: View {
    struct Item: Identifiable {
        let id: String
        let symbol: String
        let help: String
        var tint: Color = .white
        let action: () -> Void
    }

    static let size: CGFloat = 20
    static let spacing: CGFloat = 3

    let items: [Item]
    /// Width the row may use. 0 means "no limit" (a list row, a wide card).
    var available: CGFloat = 0

    private var fitting: [Item] {
        guard available > 0 else { return items }
        let count = Int((available + Self.spacing) / (Self.size + Self.spacing))
        return Array(items.prefix(max(count, 0)))
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(fitting) { item in
                EditorMediaCornerButton(symbol: item.symbol, help: item.help, tint: item.tint, action: item.action)
            }
        }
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
        var recording: RecordingSource? = nil
        var audio: AudioStyle? = nil
        var camera: CameraStyle? = nil
    }

    @Published private(set) var previewing: Previewing?
    /// The transport behind the preview. A separate object so a time tick
    /// redraws the transport row and not the picture.
    let playback = EditorAssetPreviewPlayback()
    var isPreviewing: Bool { previewing != nil }

    func preview(_ asset: MediaAsset, at path: String) {
        let next = Previewing(asset: asset, path: path)
        guard previewing != next else { return }
        previewing = next
        playback.load(kind: asset.kind, path: path, name: asset.name)
    }

    func previewRecording(_ source: RecordingSource, name: String, audio: AudioStyle, camera: CameraStyle) {
        guard let url = RecordingSourcePresentation.url(source) else { return }
        let next = Previewing(asset: MediaAsset(id: source.id, path: url.path, kind: .video, name: name),
            path: url.path, recording: source, audio: audio, camera: camera)
        guard previewing != next else { return }
        previewing = next
        playback.loadRecording(source, audio: audio, camera: camera)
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
    @Published private(set) var time: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isPlaying = false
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

    func loadRecording(_ source: RecordingSource, audio: AudioStyle, camera: CameraStyle) {
        unload()
        kind = .video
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
        guard end - start >= 0.05 else { return nil }
        return start...end
    }

    func load(kind: MediaAssetKind, path: String, name: String) {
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
            // The real length of the file, so a long recording shows how long
            // it is and the bar can be dragged across all of it.
            loader = Task { [weak self] in
                let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
                guard !Task.isCancelled, let self, self.path == path else { return }
                guard seconds.isFinite, seconds > 0 else {
                    loadError = appLocalized("无法读取素材时长")
                    return
                }
                duration = seconds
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

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard hasTransport, duration > 0 else { return }
        let start = markedRange?.lowerBound ?? 0
        let end = markedRange?.upperBound ?? duration
        // Playing from the end, or from outside the marked span, starts again
        // at the top of what is going to be added.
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
        isPlaying = false
        player?.pause()
        cameraPlayer?.pause()
        clock?.cancel(); clock = nil
    }

    func seek(to target: TimeInterval) {
        guard hasTransport else { return }
        let clamped = min(max(target, 0), max(duration, 0))
        time = clamped
        if let player {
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
    }

    func markOutHere() {
        markOut = time
        if let start = markIn, start >= time { markIn = nil }
    }

    func clearMarks() {
        markIn = nil
        markOut = nil
    }

    private func advanced(to seconds: TimeInterval) {
        guard readinessObservers.isEmpty, seconds.isFinite else { return }
        time = min(max(seconds, 0), max(duration, seconds))
        guard isPlaying, let end = markedRange?.upperBound, time >= end - 0.01 else { return }
        reachedEnd()
    }

    /// The end of the file, or of the marked span: one pass and stop, unless
    /// the viewer asked for a loop.
    private func reachedEnd() {
        guard loops else { pause(); return }
        seek(to: markedRange?.lowerBound ?? 0)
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
            case .audio:
                waveform = await MediaThumbnailCache.shared.waveform(
                    for: MediaAsset(path: previewing.path, kind: .audio, name: previewing.asset.name))
            case .video, .animation:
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

/// The audio stage: the waveform with the playhead on it and the marked span
/// washed in, so a sound reads the way the video does.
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
            .help(appLocalized(playback.isPlaying ? "暂停（空格）" : "播放（空格）"))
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
                    EditorAssetPreviewBarCenter(playback: playback)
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
