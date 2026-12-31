import Darwin
import Foundation
import RecorderCore

/// Boundaries are exact output frames, never cuts in the authored timeline.
struct PreparedVideoSpan: Equatable, Sendable {
    let range: MediaTimeRange
    let firstFrame: Int
    let frameCount: Int

    /// Subtracting a large start time can turn an exact last frame into a
    /// tiny extra frame on the local clock. The global schedule owns the count.
    static func covering(first: Int, count: Int, end: Double, rate: OutputFrameRate) throws -> Self {
        let fps = Double(rate.rawValue)
        let start = Double(first) / fps
        let duration = min(end - start, Double(count) / fps)
        guard let range = MediaTimeRange(start: start, duration: duration),
              try OutputFrameSchedule(duration: duration, frameRate: rate).frameCount == count
        else { throw OutputFrameSchedule.Error.invalidDuration }
        return Self(range: range, firstFrame: first, frameCount: count)
    }

    static func split(duration: Double, rate: OutputFrameRate, startingAt start: Int = 0,
                      protecting continuous: IndexSet = []) throws -> [Self] {
        let schedule = try OutputFrameSchedule(duration: duration, frameRate: rate)
        guard start >= 0, start <= schedule.frameCount else { throw OutputFrameSchedule.Error.invalidDuration }
        let step = rate.rawValue * 10
        var spans: [Self] = []
        var first = start
        func append(until limit: Int, uninterrupted: Bool = false) throws {
            while first < limit {
                // Do not start an independent GOP for a one- or two-frame tail.
                let last = uninterrupted || limit - first < step + rate.rawValue ? limit : first + step
                let end = last == schedule.frameCount ? duration : Double(last) / Double(rate.rawValue)
                spans.append(try covering(first: first, count: last - first, end: end, rate: rate))
                first = last
            }
        }
        for interval in continuous.rangeView(of: start..<schedule.frameCount) {
            try append(until: max(start, interval.lowerBound))
            try append(until: min(schedule.frameCount, interval.upperBound), uninterrupted: true)
        }
        try append(until: schedule.frameCount)
        return spans
    }
}

/// Per-process scratch files and short-lived leases only. Completed pictures
/// live separately so a clean exit can release every open writer and reader.
final class PreparedVideoDirectory: Sendable {
    static let reservedBytes: Int64 = 8 * 1_024 * 1_024 * 1_024
    private static let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent((Bundle.main.bundleIdentifier ?? "cn.laogou.dogsc") + ".export-preparation",
                                isDirectory: true)
    private static let process = parent.appendingPathComponent(String(getpid()), isDirectory: true)
    let url: URL

    init() throws {
        url = Self.process.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    // Use currently writable blocks, without counting purgeable files or
    // relying on a capacity value cached on an NSURL from an earlier pass.
    static func availableBytes(at url: URL) -> UInt64? {
        var info = statfs()
        guard statfs(url.path, &info) == 0, info.f_bsize > 0 else { return nil }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    static func hasSpace(for bytes: Int64) -> Bool {
        guard bytes >= 0, let free = availableBytes(at: FileManager.default.temporaryDirectory) else { return false }
        return free >= UInt64(reservedBytes) + UInt64(bytes)
    }

    /// On launch also reclaim interrupted work. Never touch an active sibling
    /// instance or any of the project's own files.
    static func reclaimInterruptedWork() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        for item in items {
            guard let pid = Int32(item.lastPathComponent), pid > 0,
                  pid == getpid() || (kill(pid, 0) == -1 && errno == ESRCH) else { continue }
            try? fm.removeItem(at: item)
        }
    }

    static func removeOnTermination() { try? FileManager.default.removeItem(at: process) }
}

final class PreparedVideoFile: Sendable {
    /// Every range from one indexed MP4 shares one filesystem lease. It
    /// survives eviction until the last reader has finished with the movie.
    private final class Lease: Sendable {
        let directory: PreparedVideoDirectory
        let url: URL
        let version: EditorMediaFileVersion

        init(directory: PreparedVideoDirectory, url: URL) {
            self.directory = directory
            self.url = url
            version = EditorMediaFileVersion(url: url)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private let lease: Lease
    let span: PreparedVideoSpan
    var url: URL { lease.url }
    var version: EditorMediaFileVersion { lease.version }
    let embedded: Bool
    /// The source GOP address can differ from the new presentation time.
    let storedFirstFrame: Int

    init(directory: PreparedVideoDirectory, span: PreparedVideoSpan, url: URL,
         embedded: Bool = false, storedFirstFrame: Int? = nil) {
        lease = Lease(directory: directory, url: url)
        self.span = span
        self.embedded = embedded
        self.storedFirstFrame = embedded ? storedFirstFrame ?? span.firstFrame : 0
    }

    init(section: PreparedVideoSpan, in movie: PreparedVideoFile, storedFirstFrame: Int? = nil) {
        lease = movie.lease
        span = section
        embedded = true
        self.storedFirstFrame = storedFirstFrame ?? section.firstFrame
    }

    init(placing file: PreparedVideoFile, at span: PreparedVideoSpan) {
        lease = file.lease
        self.span = span
        embedded = file.embedded
        storedFirstFrame = file.storedFirstFrame
    }

    var isIntact: Bool { (version.fileSize ?? 0) > 0 && version == EditorMediaFileVersion(url: url) }
}

struct PreparedVideoKey: Equatable, Sendable {
    let id: String
    let span: PreparedVideoSpan
    let layout: PreparedVideoLayout
    let package: URL?
    let owner: PreparedVideoOwner?
    let versions: Set<EditorMediaFileVersion>

    struct Address: Equatable, Sendable {
        let id: String
        let layout: PreparedVideoLayout
    }

    /// Writes always use the new address. Only a verified prior picture
    /// may be read from a different position.
    var prior: Address?
    var read: Address { prior ?? Address(id: id, layout: layout) }

    /// A movie may contain hundreds of sections backed by the same handful
    /// of files. Scope validation to one synchronous pass, never across an
    /// await, a render, or a subsequent edit.
    struct Validation {
        private let package = ProjectFiles.package
        private var owners: [PreparedVideoOwner: Bool] = [:]
        private var versions: [EditorMediaFileVersion: Bool] = [:]

        mutating func contains(_ key: PreparedVideoKey) -> Bool {
            guard package == key.package else { return false }
            if let owner = key.owner {
                let exists = owners[owner] ?? owner.exists
                owners[owner] = exists
                guard exists else { return false }
            }
            for version in key.versions {
                guard version.fileNumber != nil, version.modificationDate != nil else { return false }
                if let valid = versions[version] {
                    if !valid { return false }
                } else {
                    let valid = EditorMediaFileVersion(url: URL(fileURLWithPath: version.standardizedPath)) == version
                    versions[version] = valid
                    if !valid { return false }
                }
            }
            return true
        }
    }

    var isCurrent: Bool {
        var validation = Validation()
        return validation.contains(self)
    }
}

/// Per-export estimates. Only the disk reserve constrains new writes.
/// The shared retention ceiling is independent of the active project.
struct PreparedVideoBudget: Sendable {
    static let gb: UInt64 = 1_000_000_000
    static let baseline = 4 * gb
    let videoBytes: UInt64
    let movieBytes: UInt64
    let pcmBytes: UInt64

    /// Matching the final programme can temporarily need both the unscaled
    /// and gain-adjusted 48 kHz, stereo Float32 mixes.
    static func pcmWorkspace(seconds: Double, matchLoudness: Bool) -> UInt64 {
        UInt64(seconds * 48_000 * 8) * (matchLoudness ? 2 : 1)
    }

    init(videoBytes: UInt64, seconds: Double, matchLoudness: Bool = false) {
        self.videoBytes = videoBytes
        movieBytes = videoBytes + UInt64(seconds * Double(ExportEncodingPolicy.audioBitrate) / 8)
        pcmBytes = Self.pcmWorkspace(seconds: seconds, matchLoudness: matchLoudness)
    }

    init(request: EditorExportRequest, dimensions: CGSize) {
        let settings = request.project.exportSettings
        let size = CanvasDimensions(width: Int(dimensions.width), height: Int(dimensions.height))
        let bitrate = ExportEncodingPolicy.videoBitrate(width: size.width, height: size.height,
            frameRate: settings.frameRate.rawValue, codec: settings.resolvedVideoCodec(for: size),
            quality: settings.quality)
        let seconds = request.mediaPlan.outputDuration
        self.init(videoBytes: UInt64(Double(bitrate) * seconds / 8), seconds: seconds,
                  matchLoudness: request.project.audio.matchExportLoudness)
    }

    // Allow for variable bitrate and muxing. Round only the compaction threshold,
    // not every segment or the free-space requirement, to whole decimal GB.
    private var paddedMovie: UInt64 { movieBytes + movieBytes / 5 }
    var compactionThreshold: UInt64 {
        max(Self.baseline, (paddedMovie + Self.gb - 1) / Self.gb * Self.gb)
    }

    // A new export can need the finished MP4, a second file for fast
    // start (or missing pictures) and a temporary stereo mix. Assume the
    // eventual destination shares the system disk until the user picks it.
    var exportReserve: UInt64 {
        UInt64(PreparedVideoDirectory.reservedBytes) + 2 * paddedMovie + pcmBytes
    }

    func partWorkspace(frames: Int, total: Int) -> UInt64 {
        let estimated = UInt64(ceil(Double(paddedMovie) * Double(frames) / Double(total)))
        return 2 * estimated
    }

    /// During delivery the reserve becomes working space. Charge already
    /// encoded sections at their actual size, not the target bitrate again.
    func deliveryWorkspace(ready: [Int: PreparedVideoFile], missing: Int, total: Int) -> UInt64 {
        let extra = UInt64(ceil(Double(videoBytes) * Double(missing) / Double(total)))
        let kept = ready.values.reduce(UInt64(0)) { sum, file in
            let bytes = file.version.fileSize ?? 0
            let share = file.embedded ? bytes * UInt64(file.span.frameCount) / UInt64(total) : bytes
            return sum + share
        }
        let movie = kept + extra + (movieBytes - videoBytes)
        // Fast-start is optional. The one output file and all unfinished
        // sections must fit together with the mix before starting.
        return extra + movie + movie / 5 + pcmBytes
    }
}

/// The page file versions literal data URLs and fragment links. Script-built
/// URLs need a second check in WebKit, not a guess based on a variable name.
enum MotionPageResources {
    case embedded, verify, external

    static func classify(_ html: String) -> Self {
        func contains(_ pattern: String) -> Bool {
            // Keep matches in UTF-16. Bridging every search back to a Swift
            // String range is expensive on large inline image/font tables.
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return true }
            return regex.firstMatch(in: html, range: NSRange(location: 0, length: html.utf16.count)) != nil
        }
        if contains(#"\bfetch\s*\(|@import|XMLHttpRequest|WebSocket|\bsrcset\s*="#) { return .external }
        // Keep the whitespace and optional quote INSIDE the lookahead. An
        // optional quote before it can backtrack and match even src="data:…".
        let reference = #"(?:\b(?:src|href)\s*=(?![=>])|\burl\()"#
        let unresolved = reference + #"(?!\s*["']?\s*(?:data:|#))"#
        guard contains(unresolved) else { return .embedded }
        // Don't open a known external resource in a background pass. An
        // embedded asset table can still be assigned via image.src or url().
        guard contains(#"data:(?:image|font)/"#),
              !contains(unresolved + #"\s*["'][^'"+\s]"#) else { return .external }
        return .verify
    }
}

/// A face tracker belongs to a single renderer. Keep each continuous use in
/// one delivery pass, including the outgoing mix on the next camera shot.
/// The rest of the timeline can still be prepared, interrupted and reused.
struct PreparedBeautySections {
    private(set) var frames = IndexSet()
    private(set) var coversMovie = false

    init(project: RecorderProject, camera: TimelineMediaPlan?) {
        guard let camera, !camera.slices.isEmpty else { return }
        let rate = project.exportSettings.frameRate
        guard let total = try? OutputFrameSchedule(duration: camera.outputDuration, frameRate: rate).frameCount,
              total > 0 else { return }
        let fps = Double(rate.rawValue)
        let styles = project.segmentSceneStyles
        var tail = 0.0
        var previous: (id: UUID, sourceStart: Double, sourceEnd: Double, frameEnd: Int)?
        for slice in camera.slices {
            let style = styles[slice.segmentID]?.camera ?? project.camera
            guard !style.isHidden else { tail = 0; continue }
            if style.beauty.isEnabled { tail = slice.outputEnd + SegmentAppearanceTransition.cameraDuration }
            let end = min(slice.outputEnd, tail)
            guard slice.outputStart < end else { continue }
            var first = max(0, Int((slice.outputStart * fps).rounded(.down)))
            let last = min(total, Int((end * fps).rounded(.up)))
            guard first < last else { continue }
            // The tracker uses source time. A long insert or a retime can
            // bring two distant output intervals back to adjacent raw frames.
            // A definite rewind resets the tracker. Allow a frame of slack
            // for a cut that falls between two output ticks.
            if let previous, previous.id == slice.sourceID,
               slice.sourceStart + slice.sourceTimeScale / fps >= previous.sourceStart,
               slice.sourceStart <= previous.sourceEnd + CameraBeautyTracker.maximumTrackingGap {
                first = min(first, previous.frameEnd)
            }
            frames.insert(integersIn: first..<last)
            let sourceEnd = slice.sourceStart + (end - slice.outputStart) * slice.sourceTimeScale
            previous = (slice.sourceID, slice.sourceStart, sourceEnd, last)
        }
        coversMovie = frames.count == total
    }
}

struct PreparedVideoPlan: Sendable {
    struct Part: Sendable {
        let span: PreparedVideoSpan
        let key: PreparedVideoKey?
        let hasMotionPage: Bool
        let recentlyChanged: Bool
        var verifyMotionResources = false
    }
    let parts: [Part]
    let budget: PreparedVideoBudget
    let frameCount: Int
    let sourceSignature: Data
    let namespace: PreparedVideoNamespace

    static func requiresContinuousBeauty(project: RecorderProject, camera: TimelineMediaPlan?) -> Bool {
        !PreparedBeautySections(project: project, camera: camera).frames.isEmpty
    }

    static func canSplit(_ request: EditorExportRequest) -> Bool {
        request.outputKind == .video && request.outputRange == nil
            && (1..<86_400).contains(request.mediaPlan.outputDuration)
            && !PreparedBeautySections(project: request.project, camera: request.mediaPlan.camera).coversMovie
    }

    init?(request: EditorExportRequest, dimensions: CGSize, cursors: [CursorAssetID: CursorAssetMetrics],
          history: [String: PreparedVideoLayout] = [:], exactSpans: [PreparedVideoSpan]? = nil,
          shortSectionsIn: Range<TimeInterval>? = nil, fingerprintOrigin: PreparedVideoOwner? = nil) {
        let project = request.project
        let plan = request.mediaPlan
        let settings = project.exportSettings
        // Only manual previews may cover subsecond projects.
        let beauty = PreparedBeautySections(project: project, camera: plan.camera)
        guard request.outputRange == nil, request.outputKind == .video,
              plan.outputDuration > 0, plan.outputDuration < 86_400,
              plan.outputDuration >= 1 || exactSpans != nil, !beauty.coversMovie,
              let spans = exactSpans ?? (try? PreparedVideoSpan.split(duration: plan.outputDuration,
                  rate: settings.frameRate, protecting: beauty.frames))
        else { return nil }
        budget = PreparedVideoBudget(request: request, dimensions: dimensions)
        frameCount = spans.reduce(0) { $0 + $1.frameCount }
        let package = ProjectFiles.package
        let owner = PreparedVideoOwner(package)
        namespace = PreparedVideoNamespace(owner: owner, origin: fingerprintOrigin)
        guard let fingerprint = try? PreparedVideoFingerprint(dimensions: dimensions, cursors: cursors,
                                                              namespace: namespace, plan: plan) else { return nil }
        sourceSignature = fingerprint.sourceSignature
        let assets = request.assets
        var common = Set([assets.source.version])
        if let camera = assets.camera { common.insert(camera.version) }
        if let background = assets.wallpaper { common.insert(background.version) }
        var base = project
        base.media = project.media?.preparedVideoManifest
        base.media?.microphone = nil
        base.title = ""
        base.createdAt = Date(timeIntervalSinceReferenceDate: 0)
        base.audio = AudioStyle()
        base.recordingMarkers = []
        base.timeline.sourceSequence = .fullRecording
        base.timeline.shotCreationLens = nil
        base.timeline.primarySegmentAudioOverrides = [:]
        base.timeline.audioClips = []
        base.timeline.mediaAssets = []
        base.timeline.mediaFolders = MediaFolderIndex()
        let timeline = project.timeline
        let stickers = StickerTransitionTrack(timeline.stickerClips)
        let zooms = ZoomAnimationTrack(project.zoomAnimations, outputDuration: plan.outputDuration)
        let screenMotion = ScreenMotionTrack(timeline.screenMotionClips)
        let cameraMotion = CameraMotionTrack(timeline.cameraMotionClips)
        var files: [String: EditorMediaFileVersion] = [:]
        var pages: [String: MotionPageResources] = [:]
        func file(_ path: String) -> EditorMediaFileVersion {
            if let stored = files[path] { return stored }
            let url = ProjectFiles.url(path)
            let value = EditorMediaFileVersion(url: url)
            files[path] = value
            if HTMLMotion.isHTMLMotion(path) {
                pages[path] = (try? String(contentsOf: url, encoding: .utf8))
                    .map(MotionPageResources.classify) ?? .external
            }
            return value
        }

        let segments = plan.timelineMap.segments
        let hasScopedLooks = project.motion.lens.effectScope != nil ||
            segments.contains { $0.sceneStyle?.motion.lens.effectScope != nil }
        func cacheLens(_ resolved: RecordingLens, local: RecordingLens?) -> RecordingLens {
            // Two equal first frames need different keys when one shot
            // follows a later scene and the other has a local look.
            guard hasScopedLooks, let local else { return resolved }
            var signature = resolved
            signature.overrides = local.overrides ?? .all
            return signature
        }
        let fps = settings.frameRate.rawValue
        let prior = exactSpans == nil
            ? history.values.filter { $0.fps == fps && $0.isValid }.sorted { $0.first < $1.first }
            : []
        var pieces: [Part] = []
        func lowerBound<T>(_ items: [T], matching predicate: (T) -> Bool) -> Int {
            var lower = 0, upper = items.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if predicate(items[mid]) { upper = mid } else { lower = mid + 1 }
            }
            return lower
        }
        func evaluate(_ span: PreparedVideoSpan, changed: Bool,
                      candidates: [PreparedVideoKey.Address] = []) throws -> (part: Part, busy: Bool) {
            try Task.checkCancellation()
            // Applies to relocated history, manual previews and checkpoint
            // prefixes as well as the initial preparation grid.
            if beauty.frames.intersects(integersIn: span.frames) {
                return (Part(span: span, key: nil, hasMotionPage: false, recentlyChanged: false), false)
            }
            let range = span.range
            // Include joins and camera hand-offs around the edge. Persistent
            // motion and cut transitions can inherit state from earlier clips.
            let start = range.start - 1
            let end = range.end + 1
            func overlaps(_ timing: OverlayTiming) -> Bool {
                timing.startTime < end && timing.endTime > start
            }
            var scoped = base
            var versions = common
            var reusable = true
            var verifyMotionResources = false
            func include(_ path: String) {
                versions.insert(file(path))
                if pages[path] == .external { reusable = false }
                if pages[path] == .verify { verifyMotionResources = true }
            }
            let firstCueTime = SubtitleCue.lookupTime(at: range.start)
            let lastCueTime = SubtitleCue.lookupTime(at: Double(span.firstFrame + span.frameCount - 1) / Double(fps))
            scoped.timeline.subtitleCues = timeline.subtitleCues.filter {
                $0.timing.startTime <= lastCueTime && $0.timing.endTime > firstCueTime
            }
            scoped.timeline.mosaicClips = timeline.mosaicClips.filter { overlaps($0.timing) }
            scoped.timeline.screenEffectClips = timeline.screenEffectClips.filter { overlaps($0.timing) }
            // The local cache key drops the source sequence and may shorten
            // a settled manual zoom. Capture the actual lens before either
            // the shot start or its defining scene leaves this window.
            let shots = screenMotion.shotDependencies(in: start..<end, zooms: zooms, project: project)
            scoped.timeline.screenMotionClips = shots.spatial.map { clip in
                var local = clip
                local.lensOverride = cacheLens(project.recordingLens(for: clip), local: clip.lensOverride)
                return local
            }
            scoped.timeline.cameraMotionClips = cameraMotion.clips(influencing: start..<end)
            // Resolved zoom windows include return motion. A contiguous
            // zoom also inherits its immediate predecessor's held pose.
            var zoomIDs = Set<UUID>()
            for zoom in zooms.animations where zoom.id == shots.zoomID || (zoom.startTime < end && zoom.effectEndTime >= start) {
                zoomIDs.insert(zoom.id)
                if let prior = zooms.forTarget(zoom.target).adjacentPreviousClip(to: zoom) {
                    zoomIDs.insert(prior.id)
                }
            }
            scoped.timeline.zoomClips = zooms.animations.compactMap { zoom in
                guard zoomIDs.contains(zoom.id) else { return nil }
                var zoom = zoom
                if zoom.target == .recording {
                    zoom.lensOverride = cacheLens(project.recordingLens(for: zoom), local: zoom.lensOverride)
                }
                // After a manual entrance has finished, moving or shortening
                // that entrance does not change the held framing or its exit.
                guard zoom.origin == .manual, zoom.target == .recording, zoom.paceMode == .hold,
                      zoom.startTime + zoom.enterDuration < range.start,
                      zooms.forTarget(zoom.target).adjacentPreviousClip(to: zoom) == nil else { return zoom }
                var held = zoom
                held.startTime = min(range.start, held.endTime)
                held.enterProgressOffset = 1
                held.enterDuration = 0
                held.preferredEnterDuration = nil
                return held
            }
            // A following zoom can depend on pointer input since its entry.
            // Include the entire chain of short, still-settling aspect changes.
            var context = start
            for zoom in scoped.timeline.zoomClips {
                if zoom.origin == .automatic {
                    context = min(context, zoom.startTime - 1)
                } else if zoom.target == .recording, !project.additionalSources.isEmpty,
                          zoom.endTime < range.start, zoom.effectEndTime >= range.start {
                    // A long return can be interrupted by an earlier source cut.
                    context = min(context, zoom.endTime - 1)
                }
            }
            for motion in scoped.timeline.screenMotionClips where motion.origin == .automatic {
                context = min(context, motion.timing.startTime - 1)
            }
            if project.openingSequence.isEnabled && range.start < project.openingSequence.duration {
                context = min(context, 0)
            }
            let cutEnd = lowerBound(segments) { $0.outputStart >= end }
            var cutStart = lowerBound(segments) { $0.outputEnd > context }
            if project.cursorStyle.hideWhenIdle {
                context = min(context, range.start - project.cursorStyle.idleDelay)
            }
            for cut in segments[cutStart..<cutEnd] {
                if let cursor = cut.sceneStyle?.cursor, cursor.hideWhenIdle {
                    context = min(context, range.start - cursor.idleDelay)
                }
            }
            cutStart = lowerBound(segments) { $0.outputEnd > context }
            while cutStart > 0 && cutStart < segments.count && segments[cutStart].outputDuration < RecordingAspectTransitions.duration {
                cutStart -= 1
                context = segments[cutStart].outputStart
            }
            let cuts = segments[cutStart..<cutEnd]
            var hasPage = false
            var sources = Set<UUID>()
            for cut in cuts {
                if let name = cut.sceneStyle?.canvas.backgroundSource.sceneResourceKey,
                   let background = assets.sceneWallpapers[name] { versions.insert(background.version) }
                if let media = cut.media {
                    include(media.path)
                    if let path = media.motionPath { include(path); hasPage = true }
                    if let path = media.imagePath { include(path) }
                    for edit in media.elementEdits.values { if let path = edit.image { include(path) } }
                } else if sources.insert(cut.sourceID).inserted, let recording = assets.additionalSources[cut.sourceID] {
                    versions.insert(recording.source.version)
                    if let camera = recording.camera { versions.insert(camera.version) }
                }
            }
            // An unrelated take in the media bin must not invalidate the edit.
            scoped.additionalSources = project.additionalSources.compactMap { source in
                guard sources.contains(source.id) else { return nil }
                var picture = source
                picture.name = ""
                picture.colorIndex = nil
                picture.media = source.media.preparedVideoManifest
                picture.media.microphone = nil
                return picture
            }
            let paths = stickers.imagePaths(overlapping: range)
            scoped.timeline.stickerClips = timeline.stickerClips.filter {
                paths.contains($0.relativePath) || overlaps($0.timing)
                    || (project.openingSequence.isEnabled && range.start < project.openingSequence.duration
                        && $0.timing.startTime <= 0.0001)
            }
            for clip in scoped.timeline.stickerClips {
                if let image = assets.stickers[clip.relativePath] { versions.insert(image.version) }
            }
            scoped.timeline.videoClips = timeline.videoClips.compactMap { clip in
                guard overlaps(clip.timing) else { return nil }
                include(clip.sourcePath)
                var picture = clip
                picture.volume = 0
                picture.videoAudio = nil
                return picture
            }
            scoped.timeline.animationClips = timeline.animationClips.compactMap { clip in
                guard overlaps(clip.timing) else { return nil }
                include(clip.sourcePath)
                for edit in clip.elementEdits.values { if let path = edit.image { include(path) } }
                var picture = clip
                picture.soundtrack = nil
                return picture
            }
            let anchor = plan.timelineMap.segment(atOutputTime: range.start).map {
                PreparedVideoLayout.Anchor(segment: $0, at: range.start)
            }
            let layout = PreparedVideoLayout(first: span.firstFrame, count: span.frameCount, fps: fps, anchor: anchor)
            let match: ((PreparedPicture) -> Bool)? = history.isEmpty ? nil : { picture in
                history[picture.id(at: span.firstFrame)] == layout || candidates.contains {
                    $0.layout.anchor == anchor && $0.id == picture.id(at: $0.layout.first)
                }
            }
            let picture = try fingerprint.picture(span: span, project: scoped, cuts: cuts,
                contextStart: context, versions: versions, matches: match)
            let id = picture.id(at: span.firstFrame)
            var key = PreparedVideoKey(id: id, span: span, layout: layout, package: package, owner: owner, versions: versions)
            if history[id] != layout {
                key.prior = candidates.first {
                    $0.layout.anchor == anchor && $0.id == picture.id(at: $0.layout.first)
                }
            }
            let hit = history[key.read.id] == key.read.layout
            let busy = cuts.count >= 7 || scoped.timeline.animationClips.count >= 2
            return (Part(span: span, key: reusable ? key : nil,
                         hasMotionPage: hasPage || !scoped.timeline.animationClips.isEmpty,
                         recentlyChanged: !hit && changed, verifyMotionResources: verifyMotionResources), busy)
        }

        func hit(_ part: Part) -> Bool {
            guard let key = part.key else { return false }
            return history[key.read.id] == key.read.layout
        }
        func append(_ span: PreparedVideoSpan, depth: Int, changed: Bool) throws {
            let first = lowerBound(prior) { $0.first >= span.firstFrame }
            let end = span.firstFrame + span.frameCount
            let previouslySplit = prior[first...].prefix { $0.first < end }.contains { $0.first + $0.count <= end }
            let (part, busy) = try evaluate(span, changed: changed || previouslySplit)
            // A complete previous section always wins. For playback or an
            // interrupted interval, commit smaller sections on the same grid
            // so a later export can rediscover them through the normal history.
            let refine = shortSectionsIn?.overlaps(span.range.start..<span.range.end) == true
            if exactSpans == nil, !hit(part), depth < 2, span.frameCount >= 4 * fps,
               !beauty.frames.intersects(integersIn: span.frames),
               refine || previouslySplit || (depth == 0 && busy) {
                let count = span.frameCount / 2
                let middle = span.firstFrame + count
                let left = try PreparedVideoSpan.covering(first: span.firstFrame, count: count,
                    end: Double(middle) / Double(fps), rate: settings.frameRate)
                let right = try PreparedVideoSpan.covering(first: middle, count: span.frameCount - count,
                    end: span.range.end, rate: settings.frameRate)
                try append(left, depth: depth + 1, changed: changed || previouslySplit)
                try append(right, depth: depth + 1, changed: changed || previouslySplit)
                return
            }
            pieces.append(part)
        }
        do {
            for span in spans { try append(span, depth: 0, changed: false) }
            if exactSpans == nil, !history.isEmpty, !pieces.allSatisfy(hit) {
                let reuse = try PreparedVideoReuse(history: history, segments: segments, fps: fps, total: frameCount)
                var matches = pieces.filter(hit)
                let found = Set(matches.map { PreparedVideoReuse.Range($0.span.firstFrame, $0.span.frameCount) })
                var extra = false
                for (interval, candidates) in reuse.placements where !found.contains(interval) {
                    let span = try PreparedVideoSpan.covering(first: interval.first, count: interval.count,
                        end: plan.outputDuration, rate: settings.frameRate)
                    let (part, _) = try evaluate(span, changed: false, candidates: candidates)
                    if hit(part) { matches.append(part); extra = true }
                }
                if extra {
                    // Keep the normal refinement grid in holes. Trim its two
                    // edges to the exact adjacent GOP boundaries.
                    let grid = pieces
                    pieces.removeAll(keepingCapacity: true)
                    var cursor = 0, index = 0
                    func fill(to end: Int) throws {
                        while cursor < end {
                            while grid[index].span.firstFrame + grid[index].span.frameCount <= cursor { index += 1 }
                            let original = grid[index]
                            let upper = min(end, original.span.firstFrame + original.span.frameCount)
                            if original.span.firstFrame == cursor, original.span.frameCount == upper - cursor {
                                pieces.append(original)
                            } else {
                                let span = try PreparedVideoSpan.covering(first: cursor, count: upper - cursor,
                                    end: plan.outputDuration, rate: settings.frameRate)
                                pieces.append(try evaluate(span, changed: true).part)
                            }
                            cursor = upper
                        }
                    }
                    for part in PreparedVideoReuse.best(matches) {
                        try fill(to: part.span.firstFrame)
                        pieces.append(part)
                        cursor += part.span.frameCount
                    }
                    try fill(to: frameCount)
                }
            }
        } catch { return nil }
        parts = pieces
    }
}
/// Completed frames are not necessarily a prefix. Preserve holes so the
/// popover can show exactly which intervals are available after an edit.
struct PreparedVideoCoverage: Equatable, Sendable {
    var movieReady = false
    let total: Int
    let ranges: [Range<Int>]
    let count: Int
    var fraction: Double { total > 0 ? Double(count) / Double(total) : 0 }
    var percent: Int { total > 0 ? 100 * count / total : 0 }

    init(readyMovie: PreparedVideoSpan) {
        self.init(total: readyMovie.frameCount, spans: [readyMovie])
        movieReady = true
    }

    init(total: Int, spans: some Sequence<PreparedVideoSpan>) {
        self.total = total
        var runs: [Range<Int>] = []
        for span in spans.sorted(by: { $0.firstFrame < $1.firstFrame }) {
            let start = span.firstFrame
            let end = start + span.frameCount
            guard start >= 0, start < end, end <= total else { continue }
            if let previous = runs.last, previous.upperBound >= start {
                runs[runs.count - 1] = previous.lowerBound..<max(previous.upperBound, end)
            } else {
                runs.append(start..<end)
            }
        }
        ranges = runs
        count = runs.reduce(0) { $0 + $1.count }
    }
}

/// One editor's snapshot. The persistent limit and eviction order are shared
/// across all projects. A transient cache is also used by headless exports.
actor PreparedVideoCache {
    nonisolated let motionFrames = PreparedMotionCache()
    private let vault: PreparedVideoVault?
    private let package: URL?
    let savesResults: Bool
    private let byteLimit: UInt64
    private var directory: PreparedVideoDirectory?
    private var owner: PreparedVideoOwner?
    private var generation: UUID?
    private var budget: PreparedVideoBudget?
    private var exportReserve: UInt64 { budget?.exportReserve ?? 0 }
    private var writeRequirement: UInt64?
    private var writeFloor: UInt64 = 0
    private(set) var spaceNeeded: UInt64?
    private(set) var limitReached = false
    private var wanted = Set<String>()
    private var matched: [String: PreparedVideoSpan] = [:]
    private var finishedMovie: PreparedVideoSpan?
    private var interruptedSection: Range<TimeInterval>?
    private var transient: [String: (PreparedVideoKey, PreparedVideoFile)] = [:]

    init(byteLimit: UInt64 = 4_000_000_000, vault: PreparedVideoVault? = nil, package: URL? = nil,
         savesResults: Bool = true) {
        self.byteLimit = byteLimit
        self.vault = vault
        self.package = package?.standardizedFileURL
        self.savesResults = savesResults
    }

    func workspace() throws -> PreparedVideoDirectory {
        if let directory { return directory }
        let created = try PreparedVideoDirectory()
        directory = created
        return created
    }

    enum Pass { case delivery, idle, playback }

    func noteInterruption(of key: PreparedVideoKey) {
        guard wanted.contains(key.id), matched[key.id] == nil else { return }
        interruptedSection = key.span.range.start..<key.span.range.end
    }

    func plan(request: EditorExportRequest, dimensions: CGSize,
              cursors: [CursorAssetID: CursorAssetMetrics], pass: Pass = .delivery) throws -> PreparedVideoPlan? {
        try Task.checkCancellation()
        finishedMovie = nil
        matched.removeAll()
        wanted.removeAll()
        spaceNeeded = nil
        limitReached = false
        writeRequirement = nil
        budget = nil
        guard PreparedVideoPlan.canSplit(request) else { return nil }
        let history: [String: PreparedVideoLayout]
        var origin: PreparedVideoOwner?
        var sections: [String: PreparedVideoLayout] = [:]
        var previous: [String: PreparedVideoLayout] = [:]
        if let vault {
            let current = ProjectFiles.package
            guard package == nil || package == current, let currentOwner = PreparedVideoOwner(current),
                  owner == nil || owner == currentOwner else { return nil }
            let inventory = try savesResults ? vault.inventory(for: currentOwner) : vault.previewInventory(for: currentOwner)
            if !savesResults, inventory.pieces.isEmpty, inventory.movieID == nil, inventory.previousID == nil { return nil }
            origin = inventory.fingerprintOrigin
            history = inventory.history
            sections = inventory.sections
            previous = inventory.previousSections
            owner = currentOwner
            generation = inventory.generation
        } else {
            history = transient.mapValues { $0.0.layout }
        }
        let shortSections: Range<TimeInterval>? = switch pass {
        case .delivery: nil
        case .idle: interruptedSection
        case .playback: 0..<request.mediaPlan.outputDuration
        }
        let result = PreparedVideoPlan.resolve(request: request, dimensions: dimensions, cursors: cursors,
                                               history: history, sections: sections, previous: previous,
                                               shortSectionsIn: shortSections, fingerprintOrigin: origin)
        try Task.checkCancellation()
        budget = result?.budget
        return result
    }

    private func freeBytes() -> UInt64? {
        if let vault { return vault.freeBytes() }
        return PreparedVideoDirectory.availableBytes(at: FileManager.default.temporaryDirectory)
    }

    // Check before creating any scratch file and again before retaining it.
    // The second check sees the file already on disk: publishing a hard link
    // doesn't require a second copy. Never evict another file for that check.
    func canPrepare(workspace: UInt64 = 0, finalizingMovie: Bool = false) throws -> Bool {
        try Task.checkCancellation()
        guard savesResults else { return false }
        // Picture work must leave room for export. During final assembly
        // that same reserved MP4 + PCM space is actually being used.
        let floor = finalizingMovie ? UInt64(PreparedVideoDirectory.reservedBytes) : exportReserve
        let required = floor + workspace
        let enough: Bool
        if workspace > 0, let vault, let generation {
            enough = try vault.makeSpace(for: required, protecting: wanted, generation: generation, owner: owner)
        } else {
            enough = (freeBytes() ?? 0) >= required
        }
        spaceNeeded = enough ? nil : max(required, writeRequirement ?? 0)
        writeFloor = floor
        writeRequirement = enough && workspace > 0 ? required : nil
        return enough
    }

    func hasFreeSpace(_ required: UInt64) -> Bool {
        (freeBytes() ?? 0) >= required
    }

    // A long mix or MP4 rewrite can overlap a large download. Only test
    // the floor here: the in-flight file is already consuming its workspace.
    func shouldStopWriting() -> Bool {
        guard !Task.isCancelled, let writeRequirement, !hasFreeSpace(writeFloor) else { return false }
        spaceNeeded = writeRequirement
        return true
    }

    func canAssemble(workspace: UInt64) -> Bool {
        // The idle renderer's additional 8 GiB safety margin is not a
        // requirement for a user-initiated export.
        if hasFreeSpace(workspace) { return true }
        guard savesResults, let vault, let generation else { return false }
        return (try? vault.makeSpace(for: workspace, protecting: wanted, generation: generation, owner: owner)) == true
    }

    /// This is intentionally separate from plan/matches. Those operations
    /// change the writer's protected keys, owner generation and active leases.
    func previewCoverage(request: EditorExportRequest, dimensions: CGSize,
                         cursors: [CursorAssetID: CursorAssetMetrics],
                         audio: PreparedMovieKey.LoadedAudio? = nil) throws -> PreparedVideoCoverage? {
        try Task.checkCancellation()
        let history: [String: PreparedVideoLayout]
        var movieIDs: [String] = []
        var origin: PreparedVideoOwner?
        var sections: [String: PreparedVideoLayout] = [:]
        var previous: [String: PreparedVideoLayout] = [:]
        if let vault {
            let current = ProjectFiles.package
            guard package == nil || package == current, let currentOwner = PreparedVideoOwner(current),
                  owner == nil || owner == currentOwner else { return nil }
            let inventory = try vault.previewInventory(for: currentOwner)
            origin = inventory.fingerprintOrigin
            history = inventory.history
            sections = inventory.sections
            previous = inventory.previousSections
            movieIDs = [inventory.movieID, inventory.previousID].compactMap { $0 }
        } else {
            history = transient.filter { $0.value.1.isIntact }.mapValues { $0.0.layout }
        }
        guard let plan = PreparedVideoPlan.resolve(request: request, dimensions: dimensions,
            cursors: cursors, history: history, sections: sections, previous: previous,
            fingerprintOrigin: origin) else { return nil }
        if !movieIDs.isEmpty, let audio,
           let key = try? PreparedMovieKey(plan: plan, request: request, audio: audio.forDelivery(request)),
           movieIDs.contains(key.id), key.isCurrent {
            return PreparedVideoCoverage(readyMovie: key.span)
        }
        var spans: [PreparedVideoSpan] = []
        var validation = PreparedVideoKey.Validation()
        for part in plan.parts {
            try Task.checkCancellation()
            if let key = part.key, history[key.read.id] == key.read.layout, validation.contains(key) { spans.append(key.span) }
        }
        return PreparedVideoCoverage(total: plan.frameCount, spans: spans)
    }

    func matches(_ plan: PreparedVideoPlan) throws -> [Int: PreparedVideoFile] {
        try Task.checkCancellation()
        finishedMovie = nil
        var validation = PreparedVideoKey.Validation()
        let keys = plan.parts.compactMap(\.key).filter { validation.contains($0) }
        wanted = Set(keys.map(\.id)).union(keys.compactMap { $0.prior?.id })
        var result: [Int: PreparedVideoFile] = [:]
        if let vault {
            result = try vault.matches(keys, directory: workspace())
        } else {
            transient = transient.filter { $0.value.1.isIntact }
            for key in keys {
                if let (old, file) = transient[key.read.id], old.layout == key.read.layout,
                   old.owner == key.owner, old.package == key.package, old.versions == key.versions {
                    result[key.span.firstFrame] = PreparedVideoFile(placing: file, at: key.span)
                }
            }
        }
        try Task.checkCancellation()
        matched = [:]
        for key in keys where result[key.span.firstFrame] != nil { matched[key.id] = key.span }
        return result
    }

    var frameCount: Int { finishedMovie?.frameCount ?? matched.values.reduce(0) { $0 + $1.frameCount } }

    func coverage(total: Int) -> PreparedVideoCoverage {
        if let finishedMovie, finishedMovie.frameCount == total {
            return PreparedVideoCoverage(readyMovie: finishedMovie)
        }
        return PreparedVideoCoverage(total: total, spans: matched.values)
    }

    func movie(for key: PreparedMovieKey) throws -> PreparedVideoFile? {
        try Task.checkCancellation()
        guard let vault, key.owner == owner, key.isCurrent else { return nil }
        let movie = try vault.movie(for: key, directory: workspace())
        finishedMovie = movie?.span
        return movie
    }

    func soundtrack(for key: PreparedMovieKey) throws -> PreparedVideoFile? {
        try Task.checkCancellation()
        guard let vault, key.owner == owner, key.isCurrent else { return nil }
        return try vault.movie(for: key, directory: workspace(), audioOnly: true)
    }

    func canStoreMovie(bytes: UInt64) throws -> Bool {
        guard savesResults, let vault, let generation else { return false }
        let fits = try vault.hasRoomForMovie(bytes: bytes, generation: generation, owner: owner)
        if !fits { limitReached = true }
        return fits
    }

    func storeMovie(_ movie: PreparedVideoFile, index: PreparedMovieIndex) throws -> Bool {
        try Task.checkCancellation()
        guard let vault, let generation, let budget, owner == index.key.owner, index.key.isCurrent,
              try canPrepare(finalizingMovie: true) else { return false }
        let stored = try vault.storeMovie(movie, index: index, generation: generation,
                                          compactAfter: budget.compactionThreshold)
        finishedMovie = stored ? movie.span : nil
        return stored
    }

    /// A foreground export can finish the mix before the idle worker gets
    /// there. Remember it only if doing so requires no extra full-file copy.
    func rememberMovie(at url: URL, index: PreparedMovieIndex) throws {
        try Task.checkCancellation()
        guard index.key.isCurrent else { return }
        let directory = try workspace()
        let copy = directory.url.appendingPathComponent(UUID().uuidString + ".mp4")
        guard clonefile(url.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return }
        let movie = PreparedVideoFile(directory: directory, span: index.key.span, url: copy)
        _ = try storeMovie(movie, index: index)
    }

    /// Authorize a smaller, independently decodable section only while the
    /// original request is current. A different plan may already own the cache.
    func storePrefix(_ file: PreparedVideoFile, for prefix: PreparedVideoKey,
                     replacing original: PreparedVideoKey) throws -> Bool {
        guard wanted.contains(original.id), matched[original.id] == nil,
              original.isCurrent, prefix.owner == original.owner, prefix.package == original.package,
              prefix.span.firstFrame == original.span.firstFrame,
              prefix.span.frameCount > 0, prefix.span.frameCount < original.span.frameCount
        else { return false }
        let added = wanted.insert(prefix.id).inserted
        defer {
            if added, matched[prefix.id] == nil { wanted.remove(prefix.id) }
        }
        guard try store(file, for: prefix) else { return false }
        wanted.remove(original.id)
        return true
    }

    func store(_ file: PreparedVideoFile, for key: PreparedVideoKey, duringDelivery: Bool = false) throws -> Bool {
        try Task.checkCancellation()
        guard key.span == file.span, file.isIntact, key.isCurrent, let size = file.version.fileSize,
              try canPrepare(finalizingMovie: duringDelivery) else { return false }
        if let vault {
            guard key.owner == owner, let generation, wanted.contains(key.id) else { return false }
            switch try vault.publish(file, for: key, generation: generation, protecting: wanted) {
            case .stored: break
            case .invalidated: return false
            case .atLimit:
                limitReached = true
                return false
            }
        } else {
            guard size <= byteLimit else { return false }
            transient.removeValue(forKey: key.id)
            var total = transient.values.reduce(size) { $0 + ($1.1.version.fileSize ?? 0) }
            for id in transient.keys where total > byteLimit && !wanted.contains(id) {
                total -= transient.removeValue(forKey: id)?.1.version.fileSize ?? 0
            }
            guard total <= byteLimit else { return false }
            transient[key.id] = (key, file)
        }
        matched[key.id] = file.span
        if interruptedSection?.overlaps(file.span.range.start..<file.span.range.end) == true {
            interruptedSection = nil
        }
        return true
    }

    func discardFailedAssembly() async {
        // An ephemeral job has no persistent index to validate on reopen.
        // For a vault keep committed files, let the next plan revalidate
        // their versions and let a successful direct movie supersede them.
        if vault == nil { await clear() }
    }

    func clear() async {
        if let owner { try? vault?.remove(owner) }
        interruptedSection = nil
        finishedMovie = nil
        transient.removeAll()
        matched.removeAll()
        wanted.removeAll()
        budget = nil
        writeRequirement = nil
        spaceNeeded = nil
        limitReached = false
        generation = nil
        directory = nil
        await motionFrames.removeAll()
    }
}
