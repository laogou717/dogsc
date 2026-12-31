import AppKit
import IOKit.ps
import QuartzCore
import RecorderCore
import SwiftUI

/// Memory-pressure notifications are delivered even when our window is behind
/// another app. Let macOS recover before allocating any more video surfaces.
@MainActor
final class PreparationMemoryPressure {
    static let shared = PreparationMemoryPressure()
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
    private(set) var active = false
    let motionCaches = NSHashTable<PreparedMotionCache>.weakObjects()

    private init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.active = !self.source.data.intersection([.warning, .critical]).isEmpty
            if self.active {
                for cache in self.motionCaches.allObjects { cache.removeAll() }
            }
        }
        source.resume()
    }
}

/// Snapshot once on the main actor. Validation and fingerprinting use only
/// these values and never require a second media graph or video decoder.
struct PreparationRequest: Sendable {
    let snapshot: EditorExportSnapshot
    let project: RecorderProject
    let resources: EditorExportResources
    let session: EditorSessionID
    let normalize: Bool

    @MainActor init(context: EditorSessionContext, project: RecorderProject, media: EditorPreparedMedia, normalize: Bool) {
        session = context.id
        self.normalize = normalize
        self.project = project
        snapshot = EditorExportSnapshot(media)
        resources = EditorExportResources(project: project, wallpaperURL: context.wallpaperURL,
                                          projectURL: context.projectAssetURL)
    }

    func make() throws -> EditorExportRequest {
        try Task.checkCancellation()
        return try EditorExportRequestBuilder.make(editorSessionID: session, mediaGeneration: snapshot.generation,
            project: project, snapshot: snapshot, wallpaperURL: resources.wallpaper,
            sceneWallpaperURLs: resources.scenes, stickerURLs: resources.stickers,
            outputURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4"),
            normalizesAudioLoudness: normalize)
    }
}

/// Closing a writer only drains frames already submitted. Never wait for
/// WebKit, a wedged encoder or a slow disk indefinitely on foreground export.
struct ExportSectionHandoff: Sendable {
    let worker: Task<Double, Error>

    func finish(within limit: Duration = .milliseconds(500)) async {
        let (events, completion) = AsyncStream<Void>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: limit)
            completion.finish()
        }
        Task {
            _ = await worker.result
            completion.finish()
        }
        // Awaiting this stream also returns immediately on export cancellation.
        for await _ in events {}
        timeout.cancel()
        worker.cancel()
    }
}

/// Progress is observed by the small toolbar indicator and sheet footer only.
@MainActor @Observable
final class EditorExportPreparation {
    nonisolated static let preferenceKey = "DogSC.prepareVideoWhenIdle"
    private let vault: PreparedVideoVault?

    init(vault: PreparedVideoVault? = .application) { self.vault = vault }

    private(set) var exporting = false
    private(set) var coverage: PreparedVideoCoverage?
    // Only the progress ring/strip may show the previous count while we
    // validate a moved package. A delivery always uses the current cache.
    private var relocating: PreparedVideoCoverage?
    var displayedCoverage: PreparedVideoCoverage? { coverage ?? relocating }
    var fraction: Double { coverage?.fraction ?? 0 }
    // Transient frames are for progress feedback only. Reset on writer
    // cancellation, before exporting or when a section becomes reusable.
    private(set) var renderingRange: Range<Int>?
    var renderingFrames: Int { renderingRange?.count ?? 0 }
    var displayedFraction: Double { displayedCoverage?.fraction ?? 0 }
    enum Pause { case interaction, preview, recording, memory, temperature, lowPower, battery, unknownPower }
    var waitingForResources: Bool {
        switch pause {
        case nil, .interaction, .preview: false
        default: true
        }
    }
    private(set) var pause: Pause?
    private(set) var running = false
    private(set) var defersBeauty = false
    private(set) var unavailable = false
    private(set) var waitingForSpace = false
    private(set) var limitReached = false
    private(set) var finishedPartially = false
    private struct Target: Equatable {
        let session: EditorSessionID
        let package: URL?
        let revision: UInt64
        let media: EditorMediaSessionLifecycle
        let timing: UInt64
        let normalize: Bool
    }
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var exportingTarget: Target?
    @ObservationIgnored private var finished: Target?
    @ObservationIgnored private var cache: PreparedVideoCache?
    @ObservationIgnored private var worker: Task<Double, Error>?
    @ObservationIgnored private var jobID: UUID?
    @ObservationIgnored private var activePacer: ExportPreparationPacer?
    var preparingDuringPlayback: Bool { activePacer?.review != nil }

    func yieldToEditor() { activePacer?.yieldToInteraction() }

    func enter(_ id: EditorSessionID, revision: UInt64, media: EditorMediaSessionLifecycle, timing: UInt64,
               package: URL? = nil, normalize: Bool = AppPreferences.isAudioLoudnessNormalizationEnabled,
               defersBeauty: Bool = false) {
        let next = Target(session: id, package: package, revision: revision, media: media, timing: timing,
                          normalize: normalize)
        guard target != next || self.defersBeauty != defersBeauty else { return }
        let moving = target?.session == id && target?.package != package && target?.revision == revision
            && target?.media == media && target?.timing == timing && target?.normalize == normalize
        let previous = moving ? displayedCoverage : nil
        if target?.session != id || target?.package != package {
            reset()
            cache = PreparedVideoCache(vault: vault, package: package)
        } else {
            interrupt()
        }
        target = next
        waitingForSpace = false
        limitReached = false
        coverage = nil
        self.defersBeauty = defersBeauty
        relocating = defersBeauty ? nil : previous
        unavailable = false
        finishedPartially = false
    }

    func leave(_ id: EditorSessionID) {
        if target?.session == id { reset() }
    }

    func reset() {
        interrupt()
        waitingForSpace = false
        limitReached = false
        cache = nil
        target = nil
        defersBeauty = false
        finished = nil
        exportingTarget = nil
        coverage = nil
        relocating = nil
        unavailable = false
        finishedPartially = false
    }

    private func interrupt() {
        jobID = nil
        activePacer?.yieldToInteraction()
        activePacer?.review?.stop()
        activePacer = nil
        worker?.cancel()
        worker = nil
        renderingRange = nil
        running = false
        pause = nil
    }

    /// Recheck storage after cleanup without dropping already validated
    /// pictures or cancelling the writer of the current project.
    func resumeAfterCleanup() -> Bool {
        guard !running, !exporting, waitingForSpace || limitReached else { return false }
        finished = nil
        return true
    }

    /// Transfer the current part synchronously, before SwiftUI notices the
    /// export and cancels the background view task. The foreground plan must
    /// validate the resulting prefix against the actual export snapshot.
    func takeOpenSectionForExport() -> ExportSectionHandoff? {
        guard !exporting, !defersBeauty, let worker, !worker.isCancelled,
              activePacer?.requestCheckpoint(forExport: true) == true else { return nil }
        self.worker = nil
        return ExportSectionHandoff(worker: worker)
    }

    func beginExport(package: URL? = nil) -> PreparedVideoCache? {
        interrupt()
        exportingTarget = target
        exporting = true
        guard !defersBeauty else { return nil }
        if let cache { return cache }
        // Turning off speculative work, or opening the export sheet before
        // the preparation view mounts, does not invalidate finished pictures.
        guard let vault, let package else { return nil }
        return PreparedVideoCache(vault: vault, package: package, savesResults: false)
    }

    func endExport(delivered: Bool, preparedCoverage: PreparedVideoCoverage? = nil) {
        // A cold or partially prepared export may have won the race. Do not
        // start another encode of the same project after the user has finished.
        if delivered { finished = exportingTarget }
        if target != nil, target == exportingTarget, let preparedCoverage,
           delivered || preparedCoverage.count > 0 {
            coverage = preparedCoverage
            unavailable = fraction == 0
            finishedPartially = delivered && fraction > 0 && fraction < 1
            if delivered || preparedCoverage.movieReady {
                waitingForSpace = false
                limitReached = false
            }
        }
        exportingTarget = nil
        exporting = false
    }

    var needsPreparation: Bool { !defersBeauty && target != nil && target != finished && !exporting }

    /// A read-only check, including when reopening an unedited project.
    /// The caller owns cancellation and can compare a draft without switching targets.
    func lookup(context: EditorSessionContext, store: EditorStore, media: EditorMediaSession,
                settings: ExportSettings) async throws -> PreparedVideoCoverage? {
        guard !defersBeauty, let requested = target, requested.session == context.id, requested.revision == store.exportRevision,
              requested.media == media.lifecycle, requested.timing == media.cameraTimingRevision,
              let prepared = media.prepared, prepared.request.packageURL == context.projectIdentity.packageURL,
              prepared.outputDuration >= 10, let cache else { return nil }
        var project = store.project
        project.exportSettings = settings
        let input = PreparationRequest(context: context, project: project, media: prepared, normalize: requested.normalize)
        let tracks = PreparedMovieKey.LoadedAudio(prepared.composition)
        let pixels = VideoExporter.requestedDimensions(for: project, primary: prepared.primarySourceDisplaySize,
                                                       native: media.canvasSourceSize(for: project))
        let size = settings.outputDimensions(for: pixels)
        let metrics = CursorAssetLibrary.metricsByAssetID
        let task = Task.detached(priority: .utility) {
            try await cache.previewCoverage(request: input.make(),
                dimensions: CGSize(width: size.width, height: size.height), cursors: metrics, audio: tracks)
        }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard self.target == requested, self.cache === cache else { throw CancellationError() }
        return result
    }

    func restoreCoverage(context: EditorSessionContext, store: EditorStore, media: EditorMediaSession) async {
        guard coverage == nil, !running, needsPreparation else { return }
        let requested = target
        defer { if !Task.isCancelled, requested == target { relocating = nil } }
        do {
            let result = try await lookup(context: context, store: store, media: media,
                                          settings: store.project.exportSettings)
            guard !Task.isCancelled, !running, needsPreparation else { return }
            coverage = result
            unavailable = result == nil
            // Only a validated final mix can skip the idle pass on reopen.
            if result?.movieReady == true { finished = target }
        } catch { /* A stale or missing index cannot prevent normal preparation. */ }
    }

    // Power and thermal checks are polled once per second. Memory pressure
    // and recording priority must still revoke a permit on the very next tick.
    nonisolated static func powerPause(thermal: ProcessInfo.ThermalState, lowPower: Bool, onAC: Bool?) -> Pause? {
        if lowPower { return .lowPower }
        if thermal != .nominal { return .temperature }
        guard let onAC else { return .unknownPower }
        return onAC ? nil : .battery
    }

    private static var powerPause: Pause? {
        let info = ProcessInfo.processInfo
        let source = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let power = source.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() }
        return powerPause(thermal: info.thermalState, lowPower: info.isLowPowerModeEnabled,
                          onAC: power.map { $0 as String == kIOPSACPowerValue })
    }

    nonisolated static func resourcePause(power: Pause?, recording: Bool, memoryPressure: Bool) -> Pause? {
        if recording { return .recording }
        if memoryPressure { return .memory }
        return power
    }

    private static func currentResourcePause(power: Pause?) -> Pause? {
        resourcePause(power: power, recording: WindowCoordinator.captureNeedsPriority,
                      memoryPressure: PreparationMemoryPressure.shared.active)
    }

    static var canUseSecondEncoder: Bool {
        currentResourcePause(power: powerPause) == nil
    }

    func prepare(context: EditorSessionContext, store: EditorStore, media: EditorMediaSession,
                 playback: EditorPlaybackController) async {
        guard !Task.isCancelled, let requested = target, requested.session == context.id,
              needsPreparation, let prepared = media.prepared else { return }
        interrupt()
        func makeReview() -> PlaybackPreparation? {
            guard playback.isPlaying else { return nil }
            return PlaybackPreparation(revision: requested.revision, generation: prepared.generation,
                timing: requested.timing, discontinuity: playback.discontinuityID,
                fps: store.project.exportSettings.frameRate.rawValue)
        }
        let pacer = ExportPreparationPacer(review: makeReview())
        playback.playbackPreparation = pacer.review
        activePacer = pacer
        var hover = playback.hoverPreviewTime
        // Revoke permits on mouse-down, before the first drag/redraw. No
        // project mutation or observation invalidation on individual events.
        let eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
            .scrollWheel, .magnify, .keyDown
        ]) { event in
            pacer.yieldToInteraction()
            return event
        }
        let monitor = Task { @MainActor in
            var powerCheck = 0.0
            var power: Pause?
            var blockedSince: Double?
            while !Task.isCancelled, activePacer === pacer {
                let now = CACurrentMediaTime()
                let epoch = playback.isPlaying ? playback.discontinuityID : nil
                if pacer.review?.discontinuity != epoch {
                    let pass = makeReview()
                    pacer.replaceReview(pass, at: now)
                    playback.playbackPreparation = pass
                }
                if now >= powerCheck {
                    power = Self.powerPause
                    powerCheck = now + 1
                }
                let resource = Self.currentResourcePause(power: power)
                let busy = playback.scrubIsActive || playback.primarySeekIsPending ||
                    hover != playback.hoverPreviewTime || store.interaction != nil ||
                    (NSApp.isActive && NSEvent.pressedMouseButtons != 0)
                hover = playback.hoverPreviewTime
                pacer.pulse(playing: playback.isPlaying, busy: resource != nil || busy, at: now)
                let paused = pacer.budget(at: now) == .paused
                let waiting = paused || pacer.waitingForSection
                let reason: Pause? = waiting ? resource ?? (playback.isPlaying ? .preview : .interaction) : nil
                if pause != reason { pause = reason }
                if worker == nil || !paused {
                    blockedSince = nil
                } else if resource != nil {
                    // Recording, power and memory restrictions take priority over saving a section.
                    worker?.cancel()
                } else if (playback.isPlaying && pacer.requiresIdle) ||
                            pacer.review?.load.yielded == true || now - (blockedSince ?? now) >= 3 {
                    // Release the renderers, retaining a closed, playable prefix when possible.
                    if !pacer.requestCheckpoint() { worker?.cancel() }
                } else if blockedSince == nil {
                    blockedSince = now
                }
                do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
            }
        }
        defer {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            monitor.cancel()
            let review = pacer.review
            review?.stop()
            if playback.playbackPreparation === review { playback.playbackPreparation = nil }
            if activePacer === pacer { activePacer = nil; pause = nil }
        }
        while !Task.isCancelled, requested == target, needsPreparation, activePacer === pacer {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled, target == requested, needsPreparation,
                  activePacer === pacer, let prepared = media.prepared else { return }
            guard prepared.outputDuration >= 10 else {
                unavailable = true
                finished = requested
                return
            }
            let reviewing = playback.isPlaying
            guard pacer.budget() != .paused, reviewing == (pacer.review != nil), let cache else { continue }
            pacer.requireIdle(!reviewing)
            let playhead = playback.outputTime
            let current = UUID()
            jobID = current
            running = true
            unavailable = false
            let input = PreparationRequest(context: context, project: store.project, media: prepared,
                                           normalize: requested.normalize)
            let task = Task.detached(priority: .utility) { [weak self] in
                // The first access rasterizes the full vector cursor set.
                // Keep that work off the editor's event loop.
                try await ExportRenderInputs.prepare(request: input.make(), cursors: VideoExporter.cursorSources(), cache: cache,
                    pacer: pacer, playhead: playhead,
                    onCoverage: { [weak self] value in
                        guard let self, self.jobID == current else { return }
                        if value.movieReady || value.count > (self.coverage?.count ?? 0) {
                            self.waitingForSpace = false
                            self.limitReached = false
                        }
                        self.renderingRange = nil
                        self.coverage = value
                    }, onRendering: { [weak self] saved, rendered in
                        // A queued callback may have outlived its writer or part.
                        guard let self, self.jobID == current, self.coverage?.count == saved,
                              rendered.count > self.renderingFrames else { return }
                        self.waitingForSpace = false
                        self.limitReached = false
                        self.renderingRange = rendered
                    })
            }
            worker = task
            // Keep disk I/O off the UI heartbeat and frame submission paths.
            let diskMonitor = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard jobID == current else { return }
                    if await cache.shouldStopWriting() { task.cancel(); return }
                }
            }
            let result = await withTaskCancellationHandler { await task.result } onCancel: {
                if !pacer.exportOwnsCheckpoint { task.cancel() }
            }
            diskMonitor.cancel()
            let needed = await cache.spaceNeeded
            let atLimit = await cache.limitReached
            guard jobID == current else { return }
            jobID = nil
            worker = nil
            renderingRange = nil
            running = false
            limitReached = atLimit
            if let needed {
                // Keep the existing coverage. A full disk should neither
                // trigger a render loop nor require reopening the project.
                waitingForSpace = true
                pacer.requireIdle(false)
                repeat {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard activePacer === pacer, needsPreparation else { return }
                } while !(await cache.hasFreeSpace(needed))
                guard activePacer === pacer else { return }
                waitingForSpace = false
                continue
            }
            waitingForSpace = false
            if atLimit {
                finished = requested
                finishedPartially = fraction > 0 && fraction < 1
                return
            }
            let yielded = if case .failure(is ExportPreparationPacer.Yielded) = result { true } else { false }
            if task.isCancelled || yielded {
                pacer.requireIdle(false)
                continue
            }
            // Leave uncached WebKit scenes and the final audio mix for idle.
            if reviewing {
                if coverage?.movieReady == true { finished = requested }
                pacer.requireIdle(true)
                continue
            }
            switch result {
            case let .success(value):
                if value == 0 { coverage = nil }
                unavailable = value == 0
                finishedPartially = value > 0 && value < 1
                finished = requested
            case .failure:
                unavailable = fraction == 0
                finishedPartially = fraction > 0 && fraction < 1
            }
            return
        }
    }
}

/// Keep the expensive media snapshot and observation out of EditorView's
/// per-frame body. Opening a project alone never starts encoding.
struct EditorExportPreparationHost: View {
    let context: EditorSessionContext
    let store: EditorStore
    let mediaSession: EditorMediaSession
    let playback: EditorPlaybackController
    let previewingAsset: Bool
    let showingExport: Bool
    let preferences: EditorExportPreferenceSession
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true
    @AppStorage(PreparedVideoVault.limitKey) private var limitGB = PreparedVideoVault.defaultGB
    @AppStorage(AppPreferences.audioLoudnessNormalizationEnabledKey) private var normalize = true
    @State private var initialRevision: UInt64?
    @State private var lastProfile: ExportSettings?
    @State private var lastPackage: URL?
    @State private var armed = false
    @State private var storageRevision = 0

    private struct Trigger: Equatable {
        let package: URL?
        let revision: UInt64
        let media: EditorMediaSessionLifecycle
        let timing: UInt64
        let busy: Bool
        let enabled: Bool
        let armed: Bool
        let limit: Int
        let storageRevision: Int
        let normalize: Bool
    }

    var body: some View {
        let preparation = context.exporter.preparation
        // Transport changes revoke the lease immediately. Only a change to
        // the export inputs or editor lifetime should discard the job.
        let _ = playback.isPlaying ? playback.frameClock.revision : 0
        let playbackEpoch = playback.isPlaying ? playback.discontinuityID : nil
        let package = context.projectIdentity.packageURL
        let previews = playback.timelinePreviews
        let identity = TimelinePreviewCache.Identity(session: context.id, package: package,
            revision: store.exportRevision, media: mediaSession.lifecycle, timing: mediaSession.cameraTimingRevision)
        let trigger = Trigger(package: package,
            revision: store.exportRevision, media: mediaSession.lifecycle,
            timing: mediaSession.cameraTimingRevision,
            busy: preparation.exporting || previews.busy || previewingAsset || mediaSession.prepared?.request.packageURL != package,
            enabled: enabled, armed: armed,
            limit: limitGB, storageRevision: storageRevision, normalize: normalize)
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: identity, initial: true) { _, id in
                previews.sync(id, context: context, store: store, session: mediaSession, playback: playback)
            }
            .onChange(of: playback.restingClock.time) { _, time in previews.reader?.prime(at: time) }
            .onChange(of: preparation.exporting || WindowCoordinator.captureNeedsPriority) { _, busy in
                if busy, previews.busy { previews.cancel() }
            }
            .onChange(of: store.exportRevision, initial: true) { _, value in
                if initialRevision == nil { initialRevision = value }
                else if value != initialRevision { armed = true }
            }
            .onChange(of: showingExport, initial: true) { _, presented in
                if presented { armed = true }
            }
            .onChange(of: preferences.isPresented) { _, presented in
                if presented { armed = true }
            }
            .onChange(of: enabled) { _, enabled in
                if enabled { armed = true }
            }
            .onChange(of: playbackEpoch, initial: true) { _, epoch in
                if epoch != nil { armed = true }
                preparation.yieldToEditor()
            }
            .onChange(of: playback.scrubIsActive || playback.primarySeekIsPending || store.interaction != nil) { _, busy in
                if busy { preparation.yieldToEditor() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .clearPreparedVideoCache)) { _ in
                armed = false
                preparation.reset()
                previews.dropPictures()
            }
            .onReceive(NotificationCenter.default.publisher(for: .reclaimedPreparedVideoSpace)) { note in
                guard note.object as? URL == package, preparation.resumeAfterCleanup() else { return }
                armed = true
                storageRevision &+= 1
            }
            .onChange(of: limitGB) { _, _ in
                if preparation.limitReached || preparation.waitingForSpace { armed = true }
                preparation.reset()
                lastProfile = nil
            }
            .task(id: trigger) {
                guard !Task.isCancelled else { return }
                guard enabled else { preparation.reset(); return }
                preparation.enter(context.id, revision: trigger.revision, media: trigger.media, timing: trigger.timing,
                                  package: trigger.package, normalize: trigger.normalize,
                                  defersBeauty: PreparedBeautySections(
                                    project: store.project, camera: mediaSession.mediaPlan?.camera).coversMovie)
                guard !trigger.busy, !preparation.defersBeauty, case .ready = trigger.media else { return }
                let profile = store.project.exportSettings
                if !trigger.armed || preferences.isPresented || profile != lastProfile || lastPackage != trigger.package {
                    if lastPackage == nil || lastPackage == trigger.package {
                        do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
                    }
                    await preparation.restoreCoverage(context: context, store: store, media: mediaSession)
                    if !Task.isCancelled {
                        lastProfile = profile
                        lastPackage = trigger.package
                    }
                }
                guard trigger.armed, !Task.isCancelled else { return }
                await preparation.prepare(context: context, store: store, media: mediaSession, playback: playback)
            }
            .onDisappear {
                previews.reset()
                preparation.leave(context.id)
            }
    }
}

struct ExportPreparationSummary: View {
    let preparation: EditorExportPreparation
    @AppStorage(EditorExportPreparation.preferenceKey) private var enabled = true

    var body: some View {
        if enabled, let coverage = preparation.coverage, coverage.count > 0 {
            let label = coverage.movieReady ? appLocalized("成片已就绪") :
                String(format: appLocalized("画面已准备 %@"), coverage.displayPercentage)
            HStack(spacing: 12) {
                // The playhead can prepare a span in the middle first.
                // Show cached ranges at their real positions, including gaps.
                GeometryReader { geometry in
                    let step = geometry.size.width / CGFloat(coverage.total)
                    Path { path in
                        for range in coverage.ranges {
                            path.addRect(CGRect(x: CGFloat(range.lowerBound) * step, y: 0,
                                                width: CGFloat(range.count) * step, height: geometry.size.height))
                        }
                    }
                    .fill(EditorTheme.accent)
                }
                .frame(height: 6)
                .background(EditorTheme.chrome(0.08))
                .clipShape(Capsule())
                Text(label).monospacedDigit()
                    .font(.appUI(size: 12, weight: .medium))
                    .foregroundStyle(EditorTheme.secondaryText)
                    .fixedSize()
            }
            .padding(.horizontal, 12).frame(height: 36)
            .background(EditorTheme.chrome(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityIdentifier("editor.export.prepared")
        }
    }
}
