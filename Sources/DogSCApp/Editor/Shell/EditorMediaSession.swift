import AVFoundation
import Combine
import CoreGraphics
import Foundation
import Observation
import OSLog
import RecorderCore

/// Stable file identity plus the version fields that can change while a URL
/// remains the same. Editor media preparation keys use this value instead of
/// a path alone so replacing a recording in place cannot reuse stale assets.
struct EditorMediaFileVersion: Codable, Equatable, Hashable, Sendable {
    private(set) var standardizedPath: String
    let fileSystemNumber: UInt64?
    let fileNumber: UInt64?
    let fileSize: UInt64?
    let modificationDate: Date?

    init(url: URL) {
        let standardizedURL = url.standardizedFileURL
        standardizedPath = standardizedURL.path
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: standardizedPath
        )
        fileSystemNumber = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
        fileNumber = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        fileSize = (attributes?[.size] as? NSNumber)?.uint64Value
        modificationDate = attributes?[.modificationDate] as? Date
    }

    /// Compare a moved package without re-reading a now unrelated old path.
    /// Preserve volume, file number, byte length and modification time.
    func rebased(from package: String, to destination: String) -> Self {
        guard standardizedPath.hasPrefix(package + "/") else { return self }
        var result = self
        result.standardizedPath = destination + standardizedPath.dropFirst(package.count)
        return result
    }
}

struct EditorMediaInput: Equatable, Sendable {
    let url: URL
    let version: EditorMediaFileVersion

    init?(_ url: URL?) {
        guard let url else { return nil }
        self.url = url
        version = EditorMediaFileVersion(url: url)
    }
}

/// Immutable file identities for an imported recording. Pointer JSONL is read
/// by the background loader, never on the editor's main thread.
struct EditorRecordingSourceInput: Equatable, Sendable {
    var manifest: ProjectMediaManifest
    /// Carried so a failure can name the recording it belongs to. Renaming a
    /// recording must not re-prepare its media, so `==` ignores it.
    var name: String = ""
    let screen: EditorMediaInput?
    let camera: EditorMediaInput?
    let microphone: EditorMediaInput?
    let pointer: EditorMediaInput?
    let cameraContentCrop: NormalizedCrop?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.screen == rhs.screen && lhs.camera == rhs.camera && lhs.microphone == rhs.microphone
            && lhs.pointer == rhs.pointer && lhs.cameraContentCrop == rhs.cameraContentCrop
            && EditorMediaRequest.mediaManifestMatchesForPreparation(lhs.manifest, rhs.manifest)
    }

}

/// An exclusively leased generator. The actor reuses idle decoders so a filmstrip
/// does not reopen a hardware decode session for every picture. A cancelled
/// lease is discarded; its generator is never shared with another request.
private final class EditorMediaThumbnailRequest: @unchecked Sendable {
    private let generator: AVAssetImageGenerator

    init(source: ImmutablePreviewAsset, maximumSize: CGSize, tolerance: TimeInterval = 0) {
        generator = AVAssetImageGenerator(asset: source.asset)
        generator.videoComposition = source.videoComposition
        generator.appliesPreferredTrackTransform = source.videoComposition == nil
        generator.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.maximumSize = maximumSize
    }

    func image(at time: CMTime, timeout: Duration?) async throws -> CGImage {
        let deadline = EditorMediaThumbnailDeadline(generator: generator)
        let watchdog = timeout.map { duration in
            Task {
                do { try await Task.sleep(for: duration) } catch { return }
                deadline.expire()
            }
        }
        defer {
            watchdog?.cancel()
            // Synchronize with a firing deadline before this generator can
            // return to the idle pool and be leased by another request.
            deadline.finish()
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (image, _) = try await generator.image(at: time)
            return image
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        generator.cancelAllCGImageGeneration()
    }
}

/// The deadline belongs to one lease, not the reusable generator. A timer
/// that fires after a successful return must never cancel the next lease.
private final class EditorMediaThumbnailDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private let generator: AVAssetImageGenerator
    private var isPending = true

    init(generator: AVAssetImageGenerator) { self.generator = generator }

    func expire() {
        lock.withLock {
            guard isPending else { return }
            isPending = false
            generator.cancelAllCGImageGeneration()
        }
    }

    func finish() { lock.withLock { isPending = false } }
}

private actor EditorMediaThumbnailDecoder {
    private struct CacheKey: Hashable {
        let timeValue: Int64
        let width: Int
        let height: Int
        let toleranceValue: Int64
    }

    private struct IdleDecoder {
        let width: Int
        let height: Int
        let toleranceValue: Int64
        let request: EditorMediaThumbnailRequest
    }
    private var idleDecoders: [IdleDecoder] = []

    private static let permits = EditorThumbnailPermits(limit: 2)
    private let cacheLimit: Int
    private let requestTimeout: Duration?
    private var sourceGeneration: UInt64?
    private var inFlightRequests: [UUID: EditorMediaThumbnailRequest] = [:]
    private var cache: [CacheKey: CGImage] = [:]
    private var cacheOrder: [CacheKey] = []

    init(cacheLimit: Int = 12, requestTimeout: Duration? = nil) {
        self.cacheLimit = cacheLimit
        self.requestTimeout = requestTimeout
    }

    func image(
        source: ImmutablePreviewAsset,
        generation: UInt64,
        at assetTime: TimeInterval,
        maximumSize: CGSize,
        tolerance: TimeInterval = 0
    ) async throws -> CGImage {
        try Task.checkCancellation()
        guard assetTime.isFinite else { throw CancellationError() }
        let safeSize = CGSize(
            width: max(maximumSize.width.rounded(), 1),
            height: max(maximumSize.height.rounded(), 1)
        )
        let requestedTime = CMTime(
            seconds: max(assetTime, 0),
            preferredTimescale: 600
        )
        let cacheKey = CacheKey(
            timeValue: requestedTime.value,
            width: Int(safeSize.width),
            height: Int(safeSize.height),
            toleranceValue: Int64(floor(max(tolerance, 0) * 600))
        )

        // Actor reentrancy can deliver an old source request after a newer
        // one. It must not cancel the new source or reset its cache backwards.
        if let sourceGeneration, generation < sourceGeneration { throw CancellationError() }
        if sourceGeneration != generation {
            cancelInFlightRequests()
            sourceGeneration = generation
            cache.removeAll(keepingCapacity: true)
            cacheOrder.removeAll(keepingCapacity: true)
        }

        if let cached = cachedImage(for: cacheKey) { return cached }
        try await Self.permits.acquire()
        defer { Task { await Self.permits.release() } }
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }
        if let cached = cachedImage(for: cacheKey) { return cached }
        let requestID = UUID()
        let request: EditorMediaThumbnailRequest
        if let index = idleDecoders.firstIndex(where: {
            $0.width == cacheKey.width && $0.height == cacheKey.height
                && $0.toleranceValue == cacheKey.toleranceValue
        }) {
            request = idleDecoders.remove(at: index).request
        } else {
            // Replace an idle configuration instead of retaining two unused
            // decoders alongside the two permitted active requests.
            if !idleDecoders.isEmpty { idleDecoders.removeFirst() }
            request = EditorMediaThumbnailRequest(source: source, maximumSize: safeSize,
                tolerance: Double(cacheKey.toleranceValue) / 600)
        }
        inFlightRequests[requestID] = request
        defer { inFlightRequests.removeValue(forKey: requestID) }
        let image = try await request.image(at: requestedTime, timeout: requestTimeout)
        try Task.checkCancellation()
        guard sourceGeneration == generation else { throw CancellationError() }

        if idleDecoders.count < 2 {
            idleDecoders.append(IdleDecoder(width: cacheKey.width, height: cacheKey.height,
                toleranceValue: cacheKey.toleranceValue, request: request))
        }
        cache[cacheKey] = image
        cacheOrder.removeAll { $0 == cacheKey }
        cacheOrder.append(cacheKey)
        if cacheOrder.count > cacheLimit {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
        return image
    }

    private func cachedImage(for key: CacheKey) -> CGImage? {
        guard let image = cache[key] else { return nil }
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        return image
    }

    func invalidate() {
        cancelInFlightRequests()
        sourceGeneration = nil
        cache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
    }

    private func cancelInFlightRequests() {
        idleDecoders.removeAll()
        inFlightRequests.values.forEach { $0.cancel() }
        inFlightRequests.removeAll(keepingCapacity: true)
    }
}

/// The complete identity of work that may change decoded media or its output
/// clock. Visual styling and audio gain deliberately do not appear here: they
/// are evaluated downstream and must not reopen assets or rebuild players.
struct EditorMediaRequest: Equatable, Sendable {
    let editorSessionID: EditorSessionID
    var packageURL: URL?
    let source: EditorMediaInput?
    let camera: EditorMediaInput?
    let microphone: EditorMediaInput?
    let sourceSequence: SourceSequence
    var mediaManifest: ProjectMediaManifest?
    /// Optional immutable identity stamp when sourced from `EditorSessionMediaInputs`,
    /// enabling O(1) equality checks during SwiftUI body passes instead of scanning
    /// 100k+ pointer records element-by-element.
    let pointerEventsID: UUID?
    let pointerEvents: [PointerEventRecord]
    /// EDT-054: music/effects are part of the prepared composition.
    var audioClips: [AudioClip] = []
    var interactionSound = InteractionSoundPlan()
    var matchCuts = Set<UUID>()
    /// Speech ranges (subtitle cues) that ducking music dips under; only
    /// relevant when a music clip ducks.
    var speech: [OverlayTiming] = []
    var additionalSources: [UUID: EditorRecordingSourceInput] = [:]


    init(
        editorSessionID: EditorSessionID,
        source: EditorMediaInput?,
        camera: EditorMediaInput?,
        microphone: EditorMediaInput?,
        sourceSequence: SourceSequence,
        mediaManifest: ProjectMediaManifest?,
        pointerEvents: [PointerEventRecord],
        pointerEventsID: UUID? = nil
    ) {
        self.editorSessionID = editorSessionID
        self.source = source
        self.camera = camera
        self.microphone = microphone
        self.sourceSequence = sourceSequence
        self.mediaManifest = mediaManifest
        self.pointerEventsID = pointerEventsID
        self.pointerEvents = pointerEvents
    }

    private func matchesPointerEvents(_ other: Self) -> Bool {
        if let pointerEventsID, let id = other.pointerEventsID { return pointerEventsID == id }
        return pointerEvents == other.pointerEvents
    }

    /// Camera clock corrections are intentionally not part of the expensive
    /// media-preparation identity. They do not change a file, primary cut,
    /// waveform or audio mix; treating every 40 ms nudge as a new request used
    /// to reopen all three long assets and rebuild every AVComposition.
    static func == (lhs: EditorMediaRequest, rhs: EditorMediaRequest) -> Bool {
        return lhs.editorSessionID == rhs.editorSessionID
            && lhs.packageURL == rhs.packageURL
            && lhs.source == rhs.source
            && lhs.camera == rhs.camera
            && lhs.microphone == rhs.microphone
            && lhs.sourceSequence.matchesStructure(of: rhs.sourceSequence)
            && mediaManifestMatchesForPreparation(lhs.mediaManifest, rhs.mediaManifest)
            && lhs.matchesPointerEvents(rhs)
            && lhs.matchesAudioPlacement(rhs.audioClips)
            && lhs.matchCuts == rhs.matchCuts
            && lhs.interactionSound == rhs.interactionSound
            && lhs.additionalSources == rhs.additionalSources
    }

    func matchesAudioPlacement(_ clips: [AudioClip]) -> Bool {
        audioClips.count == clips.count && zip(audioClips, clips).allSatisfy { $0.matchesCompositionStructure(of: $1) }
    }

    /// A title edit replaces the immutable context. Keep the live player
    /// only if every input is still the very same file at its new location.
    func onlyMovesPackage(from old: Self) -> Bool {
        guard let before = old.packageURL, let after = packageURL, before != after,
              editorSessionID == old.editorSessionID, source != nil,
              sourceSequence.matchesStructure(of: old.sourceSequence),
              mediaManifest == old.mediaManifest, audioClips == old.audioClips, speech == old.speech,
              interactionSound == old.interactionSound, matchCuts == old.matchCuts,
              pointerEvents == old.pointerEvents, additionalSources.count == old.additionalSources.count
        else { return false }
        let oldPath = before.standardizedFileURL.resolvingSymlinksInPath().path
        let newPath = after.standardizedFileURL.resolvingSymlinksInPath().path
        func same(_ a: EditorMediaInput?, _ b: EditorMediaInput?) -> Bool {
            if a == b { return true }
            guard let a, let b, a.version.fileNumber != nil, a.version.fileSystemNumber != nil,
                  a.version.modificationDate != nil else { return false }
            return a.version.rebased(from: oldPath, to: newPath) == b.version
        }
        return same(old.source, source) && same(old.camera, camera) && same(old.microphone, microphone)
            && additionalSources.allSatisfy { id, next in
                guard let last = old.additionalSources[id] else { return false }
                return last.manifest == next.manifest && last.cameraContentCrop == next.cameraContentCrop
                    && same(last.screen, next.screen) && same(last.camera, next.camera)
                    && same(last.microphone, next.microphone) && same(last.pointer, next.pointer)
            }
    }

    func matchesPreparationManifests(_ project: RecorderProject) -> Bool {
        matchesPreparationManifest(project.media)
            && Set(additionalSources.keys) == Set(project.additionalSources.map(\.id))
            && project.additionalSources.allSatisfy { source in
                Self.mediaManifestMatchesForPreparation(additionalSources[source.id]?.manifest, source.media)
            }
    }

    func matchesPreparationManifest(_ manifest: ProjectMediaManifest?) -> Bool {
        Self.mediaManifestMatchesForPreparation(mediaManifest, manifest)
    }

    /// A cut changes placement, not source-file metadata. Reuse only within
    /// the same editor and file versions, with the same declared audio/video.
    func canReuseSourceTracks(from other: EditorMediaRequest) -> Bool {
        editorSessionID == other.editorSessionID
            && matchesPointerEvents(other)
            && source == other.source
            && camera == other.camera
            && microphone == other.microphone
            && Set(additionalSources.keys) == Set(other.additionalSources.keys)
            && additionalSources.allSatisfy { id, input in
                guard let previous = other.additionalSources[id] else { return false }
                return input.screen == previous.screen && input.camera == previous.camera
                    && input.microphone == previous.microphone && input.pointer == previous.pointer
                    && input.cameraContentCrop == previous.cameraContentCrop
                    && input.manifest.camera?.relativePath == previous.manifest.camera?.relativePath
                    && input.manifest.microphone?.relativePath == previous.manifest.microphone?.relativePath
                    && input.manifest.pointerEvents?.relativePath == previous.manifest.pointerEvents?.relativePath
            }
            && (mediaManifest?.camera != nil) == (other.mediaManifest?.camera != nil)
            && (mediaManifest?.microphone != nil) == (other.mediaManifest?.microphone != nil)
            && ([source, camera, microphone] + additionalSources.values.flatMap {
                [$0.screen, $0.camera, $0.microphone, $0.pointer]
            }).compactMap { $0 }.allSatisfy {
                // Session inputs are pinned; an external in-place replacement
                // must still invalidate reuse before another timeline edit.
                $0.version == EditorMediaFileVersion(url: $0.url)
            }
    }

    static func mediaManifestMatchesForPreparation(
        _ lhs: ProjectMediaManifest?,
        _ rhs: ProjectMediaManifest?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            // Camera file identity is already carried by `camera`; only the
            // relative declaration/presence is structural here. All timing
            // fields are consumed by the camera-only update path below.
            return lhs.screen == rhs.screen
                && lhs.microphone == rhs.microphone
                && lhs.pointerEvents == rhs.pointerEvents
                && lhs.camera?.relativePath == rhs.camera?.relativePath
        case (nil, _?), (_?, nil):
            return false
        }
    }

}

struct EditorCameraTimingRequest: Equatable, Sendable {
    let editorSessionID: EditorSessionID
    let sourceSequence: SourceSequence
    let cameraReferences: [UUID: ProjectMediaReference]
}

struct EditorMediaInventories: Equatable, Sendable {
    let source: MediaAssetInventory
    let camera: MediaAssetInventory
    let microphone: MediaAssetInventory

    static let empty = EditorMediaInventories(
        source: .empty,
        camera: .empty,
        microphone: .empty
    )
}

/// Result produced by the asset loader before the session attaches its own
/// monotonically increasing generation.
struct EditorPreparedMediaPayload {
    let composition: TimelineCompositionBundle
    /// Retain all original tracks for re-edits and camera-only retiming.
    let sourceTracks: TimelinePreparedSourceTracks
    let inventoriesBySource: [UUID: EditorMediaInventories]
}

struct EditorPreparedMedia {
    let generation: UInt64
    let request: EditorMediaRequest
    let payload: EditorPreparedMediaPayload

    var composition: TimelineCompositionBundle { payload.composition }
    var plan: ProjectTimelineMediaPlan { composition.plan }
    var primarySourceDisplaySize: CGSize {
        composition.recordingSources[RecordingSource.primaryID]?.screen.displaySize
            ?? CGSize(width: 1920, height: 1080)
    }
    var outputDuration: TimeInterval { plan.outputDuration }
}

enum EditorMediaSessionState {
    case empty
    case preparing(generation: UInt64)
    case ready(EditorPreparedMedia)
    case failed(generation: UInt64, message: String)
}

enum EditorMediaSessionLifecycle: Equatable {
    case empty
    case preparing(UInt64)
    case ready(UInt64)
    case failed(UInt64)
}

/// Owns one editor generation's asset inspection, media plan and immutable
/// preview compositions. AVPlayer transport stays outside this type until the
/// dedicated playback-controller migration.
@MainActor
@Observable
final class EditorMediaSession {
    typealias Preparation = (EditorMediaRequest) async throws -> EditorPreparedMediaPayload

    private static let logger = Logger(
        subsystem: "cn.laogou.dogsc",
        category: "editor-media"
    )

    private(set) var state: EditorMediaSessionState = .empty
    private(set) var cameraTimingRevision: UInt64 = 0
    private(set) var cameraTimingErrorMessage: String?
    /// The most recent ready media, kept across `.preparing` so an in-flight
    /// re-preparation (any timeline edit) does not blank the preview or
    /// silence the audio until the replacement generation is actually ready.
    /// `install` already early-returns when the generation matches, so keeping
    /// this value is enough to avoid tearing down the playing transport.
    // Consumers of the last usable frame only need the replacement. Reading
    // the progress state here made the entire workspace lay out twice.
    private(set) var prepared: EditorPreparedMedia? {
        didSet {
            let catalog = EditorRecordingCatalog(prepared)
            if recordings != catalog {
                recordings = catalog
                recordingRevision &+= 1
            }
            let duration = prepared?.outputDuration ?? 0
            if outputDuration != duration { outputDuration = duration }
        }
    }
    private(set) var recordings = EditorRecordingCatalog(nil)
    private(set) var recordingRevision: UInt64 = 0
    private(set) var outputDuration: TimeInterval = 0

    // The same timeline is queried by canvas layout, inspector previews and
    // export sizing. Only keep the source membership. Crops and dimensions
    // are resolved afresh even when the underlying sequence is unchanged.
    @ObservationIgnored private var canvasSources: (sequence: SourceSequence, ids: Set<UUID>)?

    func canvasRecordingIDs(for sequence: SourceSequence) -> Set<UUID> {
        if let cached = canvasSources, cached.sequence == sequence { return cached.ids }
        let ids = TimelinePreviewCompositionLoader.referencedSourceIDs(sequence)
        canvasSources = (sequence, ids)
        return ids
    }

    @ObservationIgnored private let preparation: Preparation
    @ObservationIgnored private var thumbnailDecoders: [String: EditorMediaThumbnailDecoder] = [:]
    private final class FilmstripCache {
        let input: EditorMediaInput
        let asset: ImmutablePreviewAsset
        let decoder = EditorMediaThumbnailDecoder(cacheLimit: 160, requestTimeout: .seconds(4))
        var frames: [Int64: CGImage] = [:]
        var order: [Int64] = []
        init(input: EditorMediaInput) {
            self.input = input
            self.asset = ImmutablePreviewAsset(AVURLAsset(url: input.url))
        }
    }
    @ObservationIgnored private var filmstripCaches: [UUID: FilmstripCache] = [:]
    @ObservationIgnored private var currentRequest: EditorMediaRequest?
    /// The recorded pointer events of the open project, in source time (the
    /// AI reads clicks from here).
    var pointerEventsBySource: [UUID: [PointerEventRecord]] {
        mediaPlan?.sources.mapValues {
            PointerTimelineAlignment.align($0.pointerEvents,
                startOffset: $0.manifest?.pointerEvents?.startOffset ?? 0,
                sourceStartTime: $0.manifest?.pointerEvents?.sourceStartTime ?? 0)
        } ?? [:]
    }
    private var generation: UInt64 = 0
    private var cameraTimingGeneration: UInt64 = 0
    private var latestCameraTimingRequest: EditorCameraTimingRequest?

    init(
        preparation: @escaping Preparation = { request in
            try await TimelinePreviewCompositionLoader.prepare(request: request)
        }
    ) {
        self.preparation = preparation
    }

    var lifecycle: EditorMediaSessionLifecycle {
        switch state {
        case .empty:
            return .empty
        case let .preparing(generation):
            return .preparing(generation)
        case let .ready(media):
            return .ready(media.generation)
        case let .failed(generation, _):
            return .failed(generation)
        }
    }

    var primarySourceDisplaySize: CGSize { recordings.displaySizes[RecordingSource.primaryID] ?? CGSize(width: 1920, height: 1080) }

    var mediaPlan: ProjectTimelineMediaPlan? {
        prepared?.plan
    }

    var sourceDurations: [UUID: TimeInterval] {
        recordings.durations
    }

    @ObservationIgnored private var pendingDuration: (generation: UInt64, sequence: SourceSequence, seconds: TimeInterval)?

    /// Use the same edit as the ruler while AVFoundation is still serving the
    /// previous composition. Keep the prepared duration for actual decoding.
    func displayDuration(for sequence: SourceSequence) -> TimeInterval {
        guard let prepared else { return 0 }
        guard !prepared.request.sourceSequence.matchesStructure(of: sequence) else {
            return prepared.outputDuration
        }
        // During a seek, the transport, time label and scrubber can ask
        // for the pending edit repeatedly before its player is ready.
        if let pendingDuration, pendingDuration.generation == prepared.generation,
           pendingDuration.sequence.matchesStructure(of: sequence) {
            return pendingDuration.seconds
        }
        let seconds = (try? TimelineMap(sourceSequence: sequence, sourceDurations: sourceDurations))?.outputDuration
            ?? prepared.outputDuration
        pendingDuration = (prepared.generation, sequence, seconds)
        return seconds
    }

    var errorMessage: String? {
        guard case let .failed(_, message) = state else { return nil }
        return message
    }

    func thumbnail(atOutputTime outputTime: TimeInterval, overlay: VideoClip? = nil,
                   maximumSize: CGSize = CGSize(width: 640, height: 360)) async -> CGImage? {
        if let overlay {
            let asset = AVURLAsset(url: ProjectFiles.url(overlay.sourcePath))
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let range = try? await track.load(.timeRange) else { return nil }
            let sourceTime = range.start.seconds + FrameVideoScene(clip: overlay, at: outputTime).sourceTime
            let request = EditorMediaThumbnailRequest(source: ImmutablePreviewAsset(asset), maximumSize: maximumSize, tolerance: 1 / 30)
            return try? await request.image(at: CMTime(seconds: sourceTime, preferredTimescale: 600), timeout: .seconds(4))
        }
        return await referenceThumbnail(prepared?.screenFrameInput(at: outputTime), maximumSize: maximumSize)
    }

    func cameraThumbnail(atOutputTime outputTime: TimeInterval, maximumSize: CGSize) async -> CGImage? {
        await referenceThumbnail(prepared?.cameraFrameInput(at: outputTime), maximumSize: maximumSize)
    }

    private func referenceThumbnail(_ frame: EditorRecordingFrameInput?, maximumSize: CGSize) async -> CGImage? {
        guard let prepared, let input = frame else { return nil }
        let decoder = thumbnailDecoders[input.cacheKey] ?? EditorMediaThumbnailDecoder()
        thumbnailDecoders[input.cacheKey] = decoder
        let expectedGeneration = prepared.generation
        do {
            let image = try await decoder.image(source: input.asset, generation: expectedGeneration,
                at: input.assetTime, maximumSize: maximumSize)
            try Task.checkCancellation()
            guard self.prepared?.generation == expectedGeneration else { return nil }
            return image
        } catch { return nil }
    }

    func filmstripThumbnail(sourceID: UUID, atSourceTime sourceTime: TimeInterval,
                            tolerance: TimeInterval) async -> CGImage? {
        guard !Task.isCancelled, sourceTime.isFinite, sourceTime >= 0,
              let prepared, let input = prepared.request.screenInput(for: sourceID) else { return nil }
        let cache: FilmstripCache
        if let existing = filmstripCaches[sourceID], existing.input == input { cache = existing }
        else {
            cache = FilmstripCache(input: input)
            filmstripCaches[sourceID] = cache
        }
        let assetTime = sourceTime + (prepared.plan.sources[sourceID]?.videoRange.start ?? 0)
        do {
            let image = try await cache.decoder.image(source: cache.asset, generation: 0, at: assetTime,
                maximumSize: CGSize(width: 220, height: 140), tolerance: tolerance)
            try Task.checkCancellation()
            guard filmstripCaches[sourceID] === cache,
                  self.prepared?.request.screenInput(for: sourceID) == input else { return nil }
            let key = CMTime(seconds: assetTime, preferredTimescale: 600).value
            cache.frames[key] = image
            cache.order.removeAll { $0 == key }
            cache.order.append(key)
            if cache.order.count > 600 { cache.frames.removeValue(forKey: cache.order.removeFirst()) }
            return image
        } catch { return nil }
    }

    /// Reuse the timeline's low-resolution frames in the export overview.
    /// Never substitute a source recording for an inserted piece of media.
    func cachedFilmstripImage(atOutputTime time: TimeInterval, tolerance: TimeInterval,
                              timeline: ProjectTimeline? = nil) -> CGImage? {
        guard let prepared, let slice = prepared.plan.primary.slice(atOutputTime: time),
              let position = slice.sourceTime(atOutputTime: time) else { return nil }
        if let media = timeline?.insertedMedia(atOutputTime: time) ?? slice.media {
            let url = ProjectFiles.url(media.motionPath ?? media.imagePath ?? media.path)
            let frames = TimelineInsertedPictures.shared.samples(version: EditorMediaFileVersion(url: url), media: media)
            let samples = TimelineScalePictures(size: nil, frames: frames)
            guard let sample = samples.nearest(Int64(position * 600), start: slice.sourceStart,
                                               duration: slice.duration * slice.sourceTimeScale, still: media.stillRole != nil),
                  media.stillRole != nil || abs(Double(sample.key) / 600 - position) <= tolerance * slice.sourceTimeScale
            else { return nil }
            return sample.value
        }
        guard let cache = filmstripCaches[slice.sourceID],
              cache.input == prepared.request.screenInput(for: slice.sourceID) else { return nil }
        let offset = prepared.plan.sources[slice.sourceID]?.videoRange.start ?? 0
        let key = (position + offset) * 600
        let start = (slice.sourceStart + offset) * 600
        let end = start + slice.duration * slice.sourceTimeScale * 600
        var best = tolerance * slice.sourceTimeScale * 600
        var result: CGImage?
        for (timestamp, image) in cache.frames {
            let sample = Double(timestamp)
            guard sample >= start, sample < end, abs(sample - key) <= best else { continue }
            best = abs(sample - key)
            result = image
        }
        return result
    }

    func overviewThumbnail(atOutputTime time: TimeInterval, timeline: ProjectTimeline? = nil) async -> CGImage? {
        guard let slice = prepared?.plan.primary.slice(atOutputTime: time),
              let position = slice.sourceTime(atOutputTime: time) else { return nil }
        // Stills and motion pages use a black movie only as a clock. Sample
        // the same visual, trim and edited fields as the timeline instead.
        if let media = timeline?.insertedMedia(atOutputTime: time) ?? slice.media,
           let path = media.motionPath ?? media.imagePath {
            let version = EditorMediaFileVersion(url: ProjectFiles.url(path))
            let sampleTime = media.stillRole == nil ? position : 0
            guard let tile = await InsertedMediaFrameCache.shared.thumbnail(media: media,
                path: version.standardizedPath, time: sampleTime), !Task.isCancelled else { return nil }
            TimelineInsertedPictures.shared.store(tile, version: version, media: media, time: sampleTime)
            return tile.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        if slice.media != nil {
            return await thumbnail(atOutputTime: time, maximumSize: CGSize(width: 160, height: 100))
        }
        // The timeline can reuse this thumbnail when scrolled to the same cut.
        let margin = min(time - slice.outputStart, slice.outputEnd - time) * slice.sourceTimeScale
        return await filmstripThumbnail(sourceID: slice.sourceID, atSourceTime: position,
                                        tolerance: min(0.25, max(0, margin - 1.0 / 30)))
    }

    func filmstripCachedFrames(sourceID: UUID, sourceStart: TimeInterval, sourceDuration: TimeInterval) -> [Int64: CGImage] {
        guard sourceStart.isFinite, sourceDuration.isFinite, sourceDuration > 0,
              let cache = filmstripCaches[sourceID], cache.input == recordings.screens[sourceID] else { return [:] }
        let offset = recordings.ranges[sourceID]?.videoRange.start ?? 0
        let offsetValue = CMTime(seconds: offset, preferredTimescale: 600).value
        return Dictionary(uniqueKeysWithValues: cache.frames.compactMap { assetTime, image in
            let sourceTime = assetTime - offsetValue
            let time = Double(sourceTime) / 600
            guard time >= sourceStart, time < sourceStart + sourceDuration else { return nil }
            return (sourceTime, image)
        })
    }

    func prepare(_ request: EditorMediaRequest) async {
        if currentRequest == request {
            switch state {
            case .preparing, .ready:
                return
            case .empty, .failed:
                break
            }
        }

        if let ready = prepared, request.onlyMovesPackage(from: ready.request) {
            let rebound = EditorPreparedMedia(generation: ready.generation, request: request, payload: ready.payload)
            currentRequest = request
            prepared = rebound
            state = .ready(rebound)
            return
        }

        generation &+= 1
        cameraTimingGeneration &+= 1
        let requestedGeneration = generation
        currentRequest = request
        state = .preparing(generation: requestedGeneration)

        do {
            let payload: EditorPreparedMediaPayload
            if let previous = prepared {
                struct SendablePayloadBox: @unchecked Sendable {
                    let payload: EditorPreparedMediaPayload
                }
                let previousRequest = previous.request
                let previousBox = SendablePayloadBox(payload: previous.payload)
                let rebuild = Task.detached(priority: .userInitiated) { () -> SendablePayloadBox? in
                    try Task.checkCancellation()
                    guard request.canReuseSourceTracks(from: previousRequest) else { return nil }
                    try Task.checkCancellation()
                    guard let rebuilt = try await TimelinePreviewCompositionLoader.rebuild(
                        request: request, reusing: previousBox.payload
                    ) else { return nil }
                    return SendablePayloadBox(payload: rebuilt)
                }
                let rebuiltBox = try await withTaskCancellationHandler(operation: {
                    try await rebuild.value
                }, onCancel: { rebuild.cancel() })
                try Task.checkCancellation()
                if let rebuiltBox {
                    payload = rebuiltBox.payload
                } else {
                    payload = try await preparation(request)
                }
            } else {
                payload = try await preparation(request)
            }
            try Task.checkCancellation()
            guard generation == requestedGeneration,
                  currentRequest == request else { return }
            let media = EditorPreparedMedia(
                generation: requestedGeneration,
                request: request,
                payload: payload
            )
            prepared = media
            state = .ready(media)
            if let latestCameraTimingRequest {
                await updateCameraTiming(latestCameraTimingRequest)
            }
        } catch is CancellationError {
            guard generation == requestedGeneration,
                  currentRequest == request else { return }
            currentRequest = nil
            state = .empty
        } catch {
            guard generation == requestedGeneration,
                  currentRequest == request else { return }
            Self.logger.error(
                "media preparation failed generation=\(requestedGeneration, privacy: .public) error=\(String(reflecting: error), privacy: .public)"
            )
            state = .failed(
                generation: requestedGeneration,
                message: error.localizedDescription
            )
        }
    }

    /// Rebuilds only the camera's timestamp composition. The primary player,
    /// screen audio, microphone mix, waveforms and file analysis remain alive.
    func updateCameraTiming(_ request: EditorCameraTimingRequest) async {
        latestCameraTimingRequest = request
        guard let ready = prepared,
              request.editorSessionID == ready.request.editorSessionID,
              ready.request.sourceSequence.matchesStructure(of: request.sourceSequence),
              ready.request.cameraReferences.mapValues(\.relativePath) == request.cameraReferences.mapValues(\.relativePath),
              ready.request.cameraReferences != request.cameraReferences else { return }
        let tracks = ready.payload.sourceTracks
        cameraTimingGeneration &+= 1
        let requestedGeneration = cameraTimingGeneration
        do {
            let updatedRequest = ready.request.updatingCameraReferences(request.cameraReferences)
            var plan = try TimelinePreviewCompositionLoader.mediaPlan(request: updatedRequest, recordings: tracks.recordings)
            plan.recordingMatches = ready.plan.recordingMatches
            let camera = try TimelineCompositionBuilder.buildCamera(plan: plan.camera,
                sources: tracks.recordings.compactMapValues(\.camera))
            try Task.checkCancellation()
            guard requestedGeneration == cameraTimingGeneration,
                  prepared?.generation == ready.generation else { return }
            let old = ready.composition
            var composition = TimelineCompositionBundle(plan: plan,
                primaryComposition: old.primaryComposition, primaryVideoTrack: old.primaryVideoTrack,
                primaryVideoTracks: old.primaryVideoTracks, primaryVideoComposition: old.primaryVideoComposition,
                recordingAudio: old.recordingAudio,
                cameraComposition: camera?.composition, cameraVideoTrack: camera?.track)
            composition.externalAudio = old.externalAudio
            composition.interactionSource = old.interactionSource
            composition.interactionTracks = old.interactionTracks
            composition.recordingSources = old.recordingSources
            composition.insertedSources = old.insertedSources
            let payload = EditorPreparedMediaPayload(composition: composition, sourceTracks: tracks,
                                                    inventoriesBySource: ready.payload.inventoriesBySource)
            let updated = EditorPreparedMedia(generation: ready.generation, request: updatedRequest, payload: payload)
            prepared = updated
            state = .ready(updated)
            cameraTimingErrorMessage = nil
            cameraTimingRevision &+= 1
        } catch is CancellationError {
            return
        } catch {
            guard requestedGeneration == cameraTimingGeneration else { return }
            cameraTimingErrorMessage = error.localizedDescription
        }
    }

    func invalidate() {
        generation &+= 1
        cameraTimingGeneration &+= 1
        currentRequest = nil
        state = .empty
        prepared = nil
        pendingDuration = nil
        let decoders = Array(thumbnailDecoders.values) + filmstripCaches.values.map(\.decoder)
        thumbnailDecoders = [:]
        filmstripCaches = [:]
        latestCameraTimingRequest = nil
        cameraTimingErrorMessage = nil
        Task { for decoder in decoders { await decoder.invalidate() } }
    }
}
