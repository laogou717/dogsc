import Foundation
import Observation
import QuartzCore
import RecorderCore

extension PreparedVideoSpan {
    var frames: Range<Int> { firstFrame..<(firstFrame + frameCount) }
}

enum TimelinePreviewRange {
    // The monitor has its own cadence, independent of the delivery preference.
    static let rate = OutputFrameRate.fps60
    static let fps = rate.rawValue

    /// Keep the monitor independent of delivery settings. Never upscale
    /// smaller recordings or promote a reduced preview to a larger export.
    static func snapshot(_ original: RecorderProject, primary: CGSize, native: CGSize) -> (RecorderProject, CGSize) {
        var project = original
        project.exportSettings = ExportSettings(frameRate: rate, resolution: .source)
        let source = VideoExporter.requestedDimensions(for: project, primary: primary, native: native)
        project.exportSettings.resolution = .fullHD
        let hd = VideoExporter.requestedDimensions(for: project, primary: primary, native: native)
        if source.width <= hd.width || source.height <= hd.height {
            project.exportSettings.resolution = .source
            return (project, CGSize(width: source.width, height: source.height))
        }
        return (project, CGSize(width: hd.width, height: hd.height))
    }

    static func frames(_ times: [Range<Double>]) -> [Range<Int>] {
        merged(times.compactMap { range in
            guard !range.isEmpty, range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
            let t = range.clamped(to: 0..<86_400)
            guard !t.isEmpty else { return nil }
            let start = Int(ceil(t.lowerBound * Double(fps) - 1e-7))
            return start..<max(start + 1, Int(ceil(t.upperBound * Double(fps) - 1e-7)))
        })
    }

    static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var result = [Range<Int>]()
        for r in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) where !r.isEmpty {
            if let last = result.last, last.upperBound >= r.lowerBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else { result.append(r) }
        }
        return result
    }

    static func subtract(_ removed: [Range<Int>], from original: [Range<Int>]) -> [Range<Int>] {
        let holes = merged(removed)
        var index = 0
        var result = [Range<Int>]()
        for interval in merged(original) {
            var cursor = interval.lowerBound
            while index < holes.count, holes[index].lowerBound < interval.upperBound {
                let hole = holes[index]
                if cursor < hole.lowerBound { result.append(cursor..<hole.lowerBound) }
                cursor = max(cursor, hole.upperBound)
                if cursor >= interval.upperBound { break }
                index += 1
            }
            if cursor < interval.upperBound { result.append(cursor..<interval.upperBound) }
        }
        return result
    }
}

struct TimelinePreviewPiece: Sendable {
    let key: PreparedVideoKey
    let file: PreparedVideoFile
    var ranges: [Range<Int>]
}

enum TimelinePreviewError: LocalizedError {
    case unavailable, incompatible, space
    var errorDescription: String? {
        switch self {
        case .unavailable: appLocalized("请先保存项目，等待素材就绪后再预渲染。")
        case .incompatible: appLocalized("此范围需要连续处理或包含无法缓存的动效资源，请使用实时预览。")
        case .space: appLocalized("预渲染空间不足，请清理缓存或释放磁盘空间。")
        }
    }
}

/// A manual render uses the same full-timeline evaluator, picture fingerprints,
/// leases and eviction budget as export. Only the monitor coverage is separate.
struct TimelinePreviewJob: Sendable {
    let vault: PreparedVideoVault
    let package: URL
    var knownDimensions: CGSize?
    var activity: TimelineMotionQueue.Load = { .idle }

    enum Command: Sendable {
        case restore
        case render([Range<Int>])
        case clear([Range<Int>])
    }

    func run(_ command: Command, request makeRequest: @autoclosure @Sendable () throws -> EditorExportRequest,
             progress: (@Sendable (Range<Int>) -> Void)? = nil,
             completed: @Sendable ([TimelinePreviewPiece]) async -> Void = { _ in }) async throws -> [TimelinePreviewPiece] {
        guard let owner = PreparedVideoOwner(package), ProjectFiles.package == package.standardizedFileURL else {
            throw TimelinePreviewError.unavailable
        }
        let records = try vault.monitorRecords(for: owner)
        if records.isEmpty, case .restore = command { return [] }
        try Task.checkCancellation()
        let request = try makeRequest()
        guard request.project.exportSettings.frameRate == TimelinePreviewRange.rate else { throw TimelinePreviewError.unavailable }
        let inventory = try vault.inventory(for: owner)
        let duration = request.mediaPlan.outputDuration
        let total = try OutputFrameSchedule(duration: duration, frameRate: TimelinePreviewRange.rate).frameCount
        let directory = try PreparedVideoDirectory()
        // Looking up an edit never needs to build another composition or load
        // video decoders when the editor already knows the output dimensions.
        let inputs: ExportRenderInputs?
        let dimensions: CGSize
        let rendering: Bool
        if case .render = command { rendering = true } else { rendering = false }
        if !rendering, let knownDimensions {
            dimensions = knownDimensions
            inputs = nil
        } else {
            let loaded = try await VideoExporter.loadInputs(request)
            dimensions = loaded.canvasSize
            inputs = loaded
        }
        let movable = records.filter { $0.value.layout.monitor?.localFirst != nil }
        let exact = records.filter { $0.value.layout.monitor?.localFirst == nil }
        // A clean insert never contains the recorded pointer. Reopening a
        // cached title should not rasterize the entire cursor library.
        let cursors = rendering || !exact.isEmpty ? VideoExporter.cursorSources() : [:]
        let metrics = cursors.mapValues(\.metrics)
        func span(_ frames: Range<Int>) throws -> PreparedVideoSpan {
            try .covering(first: frames.lowerBound, count: frames.count, end: duration, rate: TimelinePreviewRange.rate)
        }
        func plan(_ spans: [PreparedVideoSpan]) throws -> PreparedVideoPlan {
            try Task.checkCancellation()
            guard let result = PreparedVideoPlan(request: request, dimensions: dimensions,
                cursors: metrics, exactSpans: spans, fingerprintOrigin: inventory.fingerprintOrigin)
            else { throw TimelinePreviewError.incompatible }
            return result
        }

        let candidates: [Range<Int>]?
        if !movable.isEmpty { candidates = nil }
        else if case .render(let ranges) = command { candidates = ranges }
        else { candidates = [] }
        let motion = try TimelineMotionMap(request: request, dimensions: dimensions,
            namespace: PreparedVideoNamespace(owner: owner, origin: inventory.fingerprintOrigin), ranges: candidates)

        // Ordinary composites (including old versions retained for undo)
        // still require an exact match against the whole visual edit.
        var pieces: [TimelinePreviewPiece] = []
        if !exact.isEmpty {
            let frames = Set(exact.values.filter { $0.layout.first + $0.layout.count <= total }
                .map { $0.layout.first..<($0.layout.first + $0.layout.count) })
            let spans = try frames.map(span)
            let keys = try plan(spans).parts.compactMap(\.key).compactMap { key -> PreparedVideoKey? in
                guard key.isCurrent else { return nil }
                let preview = key.monitorKey(nil, isolated: false)
                if exact[preview.id]?.layout == preview.layout { return preview }
                return exact[key.id]?.layout == key.layout ? key : nil
            }
            // After a partial clear two files may start at the same frame.
            for group in Dictionary(grouping: keys, by: { $0.span.frameCount }).values {
                let files = try vault.matches(group, directory: directory)
                for key in group {
                    guard let record = exact[key.id], let file = files[key.span.firstFrame], !file.embedded else { continue }
                    pieces.append(.init(key: key, file: file, ranges: record.ranges))
                }
            }
        }
        if !movable.isEmpty {
            pieces += try motion.restore(movable, vault: vault, directory: directory, owner: owner, package: package.standardizedFileURL)
        }
        try Task.checkCancellation()
        var protected = Set(pieces.map(\.key.id))
        switch command {
        case .restore: return pieces
        case .clear(let ranges):
            var removals: [String: [Range<Int>]] = [:]
            for piece in pieces {
                let offset = piece.key.layout.first + piece.file.storedFirstFrame - piece.file.span.firstFrame
                for range in ranges {
                    let intersection = range.clamped(to: piece.file.span.frames)
                    guard !intersection.isEmpty else { continue }
                    removals[piece.key.id, default: []].append((intersection.lowerBound + offset)..<(intersection.upperBound + offset))
                }
            }
            try vault.clearMonitor(removals, owner: owner)
            return pieces.compactMap { piece in
                var result = piece
                let offset = piece.key.layout.first + piece.file.storedFirstFrame - piece.file.span.firstFrame
                let removed = (removals[piece.key.id] ?? []).map { ($0.lowerBound - offset)..<($0.upperBound - offset) }
                result.ranges = TimelinePreviewRange.subtract(removed, from: piece.ranges)
                return result.ranges.isEmpty ? nil : result
            }
        case .render(let ranges):
            guard let inputs else { throw TimelinePreviewError.unavailable }
            let missing = TimelinePreviewRange.subtract(pieces.flatMap(\.ranges),
                from: ranges.map { $0.clamped(to: 0..<total) })
            if missing.isEmpty { return pieces }
            // Keep edits and cancellation local to one short piece, aligning
            // cuts to the output frame grid, never to source media time.
            let segments = request.mediaPlan.timelineMap.segments
            let step = TimelinePreviewRange.fps
            let cuts = segments.map { Int(ceil($0.outputStart * Double(step) - 1e-7)) }
            let animations = TimelinePreviewRange.frames(request.project.timeline.animationClips.map {
                $0.timing.startTime..<$0.timing.endTime
            })
            var spans = [PreparedVideoSpan]()
            var cutIndex = 0
            for range in missing {
                var start = range.lowerBound
                while start < range.upperBound {
                    while cutIndex < cuts.count, cuts[cutIndex] <= start { cutIndex += 1 }
                    let nextCut = cutIndex < cuts.count ? cuts[cutIndex] : total
                    let maximum = min(range.upperBound, nextCut, start + 3 * step)
                    let page = (cutIndex > 0 && segments[cutIndex - 1].media?.motionPath != nil)
                        || animations.contains { $0.overlaps(start..<maximum) }
                    let end = page ? min(maximum, start + step / 2) : maximum
                    spans.append(try span(start..<end))
                    start = end
                }
            }
            // Build the fingerprint and classify inline page resources once
            // for all the short sections instead of once per writer.
            let initial = try plan(spans)
            let session = ExportHTMLMotionSession(verifyResources: true, activity: activity)
            defer { Task { @MainActor in session.close() } }
            var scheduledUntil = -1
            for part in initial.parts {
                try Task.checkCancellation()
                guard let original = part.key, original.isCurrent else { throw TimelinePreviewError.incompatible }
                let frames = part.span.frames
                let placement = motion.placement(for: frames)
                let isolated = try placement.map { try motion.isIsolated(frames, in: $0) } ?? false
                let key = placement == nil ? original : original.monitorKey(placement, isolated: isolated)
                guard key.isCurrent else { throw CancellationError() }
                let file: PreparedVideoFile
                if let existing = try vault.matches([key], directory: directory)[key.span.firstFrame], !existing.embedded {
                    file = existing
                    scheduledUntil = -1
                } else {
                    let bytes = initial.budget.partWorkspace(frames: part.span.frameCount, total: total)
                    guard try vault.makeSpace(for: UInt64(PreparedVideoDirectory.reservedBytes) + bytes,
                        protecting: protected, generation: inventory.generation, owner: owner) else { throw TimelinePreviewError.space }
                    if let placement, frames.lowerBound >= scheduledUntil {
                        let end = missing.first(where: { $0.contains(frames.lowerBound) })?.upperBound ?? frames.upperBound
                        scheduledUntil = min(end, placement.output.upperBound)
                        let local = placement.local(frames.lowerBound)..<placement.local(scheduledUntil)
                        let page = isolated ? motion.firstPage(at: frames.lowerBound, inputs: inputs) : nil
                        await session.preparePreview(local, page: page)
                    }
                    file = try await withTaskCancellationHandler {
                        try await inputs.renderPart(part.span, directory: directory, cursors: cursors, idle: false,
                            verifyMotionResources: part.verifyMotionResources, previewSession: placement == nil ? nil : session,
                            omitPreviewSubtitles: isolated, progress: { fraction in
                                let count = min(frames.count, max(0, Int((fraction * Double(frames.count)).rounded())))
                                progress?(frames.lowerBound..<(frames.lowerBound + count))
                            })
                    } onCancel: {
                        // An independent WebKit seek may outlive the writer.
                        Task { @MainActor in session.close() }
                    }
                }
                try Task.checkCancellation()
                guard key.isCurrent else { throw CancellationError() }
                guard try vault.store(file, for: key, generation: inventory.generation, protecting: protected, forMonitor: true)
                else { throw TimelinePreviewError.space }
                protected.insert(key.id)
                pieces.append(.init(key: key, file: file, ranges: [part.span.frames]))
                await completed(pieces)
            }
            return pieces
        }
    }
}

@MainActor @Observable
final class TimelinePreviewCache {
    struct Identity: Equatable {
        let session: EditorSessionID
        let package: URL?
        let revision: UInt64
        let media: EditorMediaSessionLifecycle
        let timing: UInt64
    }

    private(set) var ready: [Range<Int>] = []
    private(set) var pending: [Range<Int>] = []
    private(set) var writing: Range<Int>?
    private(set) var busy = false
    private(set) var reader: TimelinePreviewReader?
    private var identity: Identity?
    private var generation: UInt64?
    @ObservationIgnored private var input: PreparationRequest?
    @ObservationIgnored private var dimensions: CGSize?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private weak var playback: EditorPlaybackController?

    @ObservationIgnored private weak var store: EditorStore?
    @ObservationIgnored private weak var session: EditorMediaSession?

    func current(generation: UInt64) -> TimelinePreviewReader? {
        guard let reader, let identity, let store, let session,
              identity.revision == store.exportRevision, self.generation == generation,
              identity.timing == session.cameraTimingRevision, store.interaction == nil,
              !store.comparesScreenEffects else { return nil }
        return reader
    }

    func sync(_ id: Identity, context: EditorSessionContext, store: EditorStore,
              session: EditorMediaSession, playback: EditorPlaybackController) {
        reset()
        guard case .ready = id.media, let media = session.prepared,
              media.request.packageURL == id.package, id.package != nil else { return }
        self.playback = playback
        self.store = store
        self.session = session
        let project = store.project
        identity = id
        generation = media.generation
        let (copy, size) = TimelinePreviewRange.snapshot(project, primary: media.primarySourceDisplaySize,
                                                        native: session.canvasSourceSize(for: project))
        dimensions = size
        input = PreparationRequest(context: context, project: copy, media: media, normalize: false)
        start(.restore)
    }

    func dropPictures() {
        cancel()
        reader?.invalidate()
        reader = nil
        ready = []
    }

    func reset() {
        dropPictures()
        identity = nil
        input = nil
        generation = nil
    }

    func cancel() {
        token = UUID()
        task?.cancel()
        task = nil
        busy = false
        pending = []
        writing = nil
    }

    private func install(_ pieces: [TimelinePreviewPiece], token: UUID) {
        guard self.token == token else { return }
        writing = nil
        ready = TimelinePreviewRange.merged(pieces.flatMap(\.ranges))
        pending = TimelinePreviewRange.subtract(ready, from: pending)
        if pieces.isEmpty {
            reader?.invalidate()
            reader = nil
        } else if let reader {
            reader.update(pieces)
            if playback?.isPlaying != true { reader.prime(at: playback?.outputTime ?? 0) }
        } else {
            reader = TimelinePreviewReader(pieces: pieces)
            reader?.prime(at: playback?.outputTime ?? 0)
        }
    }

    func start(_ command: TimelinePreviewJob.Command, onError: @escaping @MainActor (String) -> Void = { _ in }) {
        guard let package = identity?.package, let input, let vault = PreparedVideoVault.application else {
            onError(TimelinePreviewError.unavailable.localizedDescription)
            return
        }
        cancel()
        let id = token
        let job = TimelinePreviewJob(vault: vault, package: package, knownDimensions: dimensions,
            activity: { [weak playback, weak store] in
                guard let playback, let store else { return .interacting }
                if playback.scrubIsActive || playback.primarySeekIsPending || playback.hoverPreviewTime != nil
                    || store.interaction != nil { return .interacting }
                guard playback.isPlaying else { return .idle }
                let load = playback.timelinePreviews.reader?.load
                return load?.monitorIsSmooth(at: CACurrentMediaTime()) == true ? .cachedPlayback : .playing
            })
        switch command {
        case .restore: break
        case .clear: busy = true
        case .render(let ranges):
            pending = TimelinePreviewRange.subtract(ready, from: ranges)
            busy = true
        }
        let manual = busy
        task = Task { [weak self] in
            do {
                if !manual { try await Task.sleep(for: .milliseconds(150)) }
                try Task.checkCancellation()
                let onProgress: @Sendable (Range<Int>) -> Void = { [weak self] frames in
                    Task { @MainActor in
                        guard let self, self.token == id, self.pending.contains(where: { $0.overlaps(frames) }) else { return }
                        self.writing = frames
                    }
                }
                let worker = Task.detached(priority: manual ? .userInitiated : .utility) { [weak self] in
                    try await job.run(command, request: input.make(), progress: onProgress) { [weak self] pieces in
                        await self?.install(pieces, token: id)
                    }
                }
                let pieces = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard let self, self.token == id else { return }
                if self.ready != TimelinePreviewRange.merged(pieces.flatMap(\.ranges)) {
                    self.install(pieces, token: id)
                }
            } catch {
                guard self?.token == id else { return }
                if manual, !(error is CancellationError) { onError(appErrorDescription(error)) }
            }
            if self?.token == id { self?.cancel() }
        }
    }
}
