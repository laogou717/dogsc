import AVFoundation
import CoreImage
import Foundation
import RecorderCore

/// One immutable media graph per job. Every segment uses the same full-project
/// render plan. Only the output frame interval and writer change.
struct ExportRenderInputs {
    let request: EditorExportRequest
    let media: TimelineCompositionBundle
    let canvasSize: CGSize
    let wallpaperImage: CIImage?
    let wallpaperVideo: LoadedVideoAsset?
    let sceneWallpaperImages: [String: CIImage]
    let sceneWallpaperVideos: [String: LoadedVideoAsset]

    typealias Cursors = [CursorAssetID: CursorRenderSource]
    typealias Progress = @Sendable (Double) -> Void

    func pipeline(to destination: URL, cursors: Cursors, range: MediaTimeRange?,
                  audio: RenderedExportAudio?, mode: DirectExportPipeline.VideoMode,
                  pacer: ExportPreparationPacer? = nil,
                  stage: @escaping @Sendable (ExportStage) -> Void = { _ in },
                  progress: Progress? = nil) async throws -> DirectExportPipeline {
        try Task.checkCancellation()
        return try await DirectExportPipeline(
            media: media, wallpaperImage: wallpaperImage, wallpaperVideo: wallpaperVideo,
            sceneWallpaperImages: sceneWallpaperImages, sceneWallpaperVideos: sceneWallpaperVideos,
            imageURLs: request.assets.stickers.mapValues(\.url), outputURL: destination,
            canvasSize: canvasSize, project: request.project, cursorSources: cursors,
            frameRate: request.project.exportSettings.frameRate, outputRange: range,
            preparedAudio: audio, mode: mode, preparationPacer: pacer, stageHandler: stage, progressHandler: progress)
    }

    private func renderPart(_ span: PreparedVideoSpan, directory: PreparedVideoDirectory,
                            cursors: Cursors, idle: Bool, pacer: ExportPreparationPacer? = nil,
                            alongside: (() async throws -> Void)? = nil,
                            progress: Progress? = nil) async throws -> PreparedVideoFile {
        let url = directory.url.appendingPathComponent(UUID().uuidString + ".mp4")
        do {
            let writer = try await pipeline(to: url, cursors: cursors, range: span.range, audio: nil,
                                            mode: .segment(idle: idle), pacer: pacer, progress: progress)
            if let alongside {
                async let pictures: Void = writer.run()
                try await alongside()
                try await pictures
            } else {
                try await writer.run()
            }
            try Task.checkCancellation()
            let written: PreparedVideoSpan
            if let count = writer.checkpointFrames {
                written = try .covering(first: span.firstFrame, count: count, end: span.range.end,
                                        rate: request.project.exportSettings.frameRate)
            } else {
                written = span
            }
            return PreparedVideoFile(directory: directory, span: written, url: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// A finished movie is independent of the availability of its fragments.
    /// Try that first, then partial pictures, then a fresh render.
    func exportVideo(to destination: URL, cursors: Cursors, cache: PreparedVideoCache?,
                     stage: @escaping @Sendable (ExportStage) -> Void, progress: Progress?) async throws -> Int {
        var movieKey: PreparedMovieKey?
        var reused = 0
        if let cache, request.outputRange == nil,
           let plan = try? await cache.plan(request: request, dimensions: canvasSize, cursors: cursors.mapValues(\.metrics)) {
            movieKey = try? PreparedMovieKey(plan: plan, request: request, audio: .init(media))
            if let key = movieKey, let movie = try? await cache.movie(for: key) {
                do {
                    try ExportFileTransaction.stageMovie(movie, at: destination, progress: progress)
                    try request.assets.validateCurrentVersions()
                    guard key.isCurrent else { throw VideoExporterError.exportFailed("预处理期间素材已变化") }
                    return plan.frameCount
                } catch {
                    // A destination failure won't improve by encoding again.
                    guard !movie.isIntact else { throw error }
                    try prepareRetry(after: error, at: destination)
                }
            }
            do {
                reused = try await assembleIfAvailable(plan: plan, key: movieKey, cache: cache, to: destination,
                                                       cursors: cursors, stage: stage, progress: progress)
            } catch {
                try prepareRetry(after: error, at: destination)
                await cache.clear()
            }
        }
        if reused == 0 {
            try await renderDirect(to: destination, cursors: cursors, stage: stage, progress: progress)
        }
        try Task.checkCancellation()
        if let cache, let movieKey, let size = EditorMediaFileVersion(url: destination).fileSize,
           (try? await cache.canStoreMovie(bytes: size)) == true, movieKey.isCurrent {
            let index = await movieIndex(at: destination, key: movieKey, cursors: cursors)
            try? await cache.rememberMovie(at: destination, index: index)
        }
        return reused
    }

    private func movieIndex(at url: URL, key: PreparedMovieKey, cursors: Cursors) async -> PreparedMovieIndex {
        (try? await PreparedMovieIndex.build(at: url, key: key, inputs: self, cursors: cursors))
            ?? PreparedMovieIndex(key: key)
    }

    private func prepareRetry(after error: Error, at destination: URL? = nil) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? VideoExporterError) == .cancelled
            || (error as? AVError)?.code == .diskFull
            || (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw error }
        try request.assets.validateCurrentVersions()
        if let destination { try? FileManager.default.removeItem(at: destination) }
    }

    private func renderDirect(to destination: URL, cursors: Cursors,
                              stage: @escaping @Sendable (ExportStage) -> Void, progress: Progress?) async throws {
        try Task.checkCancellation()
        if let plan = await ParallelVideoExport.supported(request: request, dimensions: canvasSize) {
            do {
                try await renderParallel(plan, to: destination, cursors: cursors, stage: stage, progress: progress)
                return
            } catch {
                // A busy second encoder or incompatible track descriptions
                // must still allow a conventional export.
                try prepareRetry(after: error, at: destination)
            }
        }
        if let span = shortExportSpan() {
            do {
                try await renderWithConcurrentMix(span, to: destination, cursors: cursors, stage: stage,
                                                  progress: progress)
                return
            } catch {
                try prepareRetry(after: error, at: destination)
            }
        }
        let audio = try await RenderedExportAudio.prepare(media: media, project: request.project,
            outputRange: request.outputRange, normalizesLoudness: request.normalizesAudioLoudness)
        try await pipeline(to: destination, cursors: cursors, range: request.outputRange, audio: audio,
                           mode: .render, stage: stage, progress: progress).run()
    }

    /// A short excerpt can still have minutes of source audio to normalize
    /// or volume ramps to read from the start. Overlap that work with the
    /// single video encoder. Bound the extra temporary track to one minute.
    private func shortExportSpan() -> PreparedVideoSpan? {
        let length = request.outputRange?.duration ?? media.plan.outputDuration
        guard !media.mixedAudioTracks.isEmpty, (1...60).contains(length),
              media.plan.outputDuration >= 60,
              request.normalizesAudioLoudness || (request.outputRange?.start ?? 0) >= 60 else { return nil }
        let settings = request.project.exportSettings
        let size = CanvasDimensions(width: Int(canvasSize.width), height: Int(canvasSize.height))
        let rate = settings.frameRate
        let bitrate = ExportEncodingPolicy.videoBitrate(width: size.width, height: size.height,
            frameRate: rate.rawValue, codec: settings.resolvedVideoCodec(for: size), quality: settings.quality)
        let pcm = PreparedVideoBudget.pcmWorkspace(seconds: length, matchLoudness: request.project.audio.matchExportLoudness)
        guard PreparedVideoDirectory.hasSpace(for: Int64(length * Double(bitrate) / 8 * 3) + Int64(pcm)),
              let schedule = try? OutputFrameSchedule(duration: length, frameRate: rate) else { return nil }
        return try? PreparedVideoSpan.covering(first: 0, count: schedule.frameCount, end: length, rate: rate)
    }

    private func renderWithConcurrentMix(_ span: PreparedVideoSpan, to destination: URL, cursors: Cursors,
                                         stage: @escaping @Sendable (ExportStage) -> Void, progress: Progress?) async throws {
        let directory = try PreparedVideoDirectory()
        let track = directory.url.appendingPathComponent("selection.mp4")
        let writer = try await pipeline(to: track, cursors: cursors, range: request.outputRange,
            audio: nil, mode: .picturesOnly, progress: { progress?(0.95 * $0) })
        async let video: Void = writer.run()
        let audio = try await RenderedExportAudio.prepare(media: media, project: request.project,
            outputRange: request.outputRange, normalizesLoudness: request.normalizesAudioLoudness)
        try await video
        try Task.checkCancellation()
        let file = PreparedVideoFile(directory: directory, span: span, url: track)
        try await pipeline(to: destination, cursors: cursors, range: request.outputRange, audio: audio,
            mode: .assemble([file]), stage: stage, progress: { progress?(0.95 + 0.05 * $0) }).run()
    }

    private func assembleIfAvailable(plan: PreparedVideoPlan, key: PreparedMovieKey?,
                                     cache: PreparedVideoCache, to destination: URL,
                                     cursors: Cursors, stage: @escaping @Sendable (ExportStage) -> Void,
                                     progress: Progress?) async throws -> Int {
        let ready = try await cache.matches(plan)
        // With the reusable pictures now protected, let a larger delivery
        // profile reclaim unrelated cache even if the idle job never ran.
        await cache.reclaimForExport()
        let reused = ready.values.reduce(0) { $0 + $1.span.frameCount }
        guard reused > 0 else { return 0 }
        let missing = plan.frameCount - reused
        let extra = UInt64(Double(plan.budget.videoBytes) * Double(missing) / Double(plan.frameCount))
        guard extra == 0 || PreparedVideoDirectory.hasSpace(
            for: Int64(extra + plan.budget.movieBytes + plan.budget.pcmBytes)) else { return 0 }

        var audio = try await cachedSoundtrack(key, cache: cache)
        // Decode and mix while encoding the first missing region. Only the
        // final writer needs the mix, even when there are many small edits.
        let mix = {
            guard audio == nil else { return }
            audio = try await RenderedExportAudio.prepare(media: media, project: request.project,
                normalizesLoudness: request.normalizesAudioLoudness)
        }
        if missing == 0 { try await mix() }
        let directory = try await cache.workspace()
        var files: [PreparedVideoFile] = []
        var rendered = 0
        var i = 0
        // Combine adjacent misses so a partially warmed export does not
        // restart the encoder for every piece of an untouched suffix.
        let units = Double(missing) + Double(plan.frameCount) * 0.05
        while i < plan.parts.count {
            try Task.checkCancellation()
            let part = plan.parts[i]
            if let file = ready[part.span.firstFrame] {
                files.append(file)
                i += 1
                continue
            }
            var last = i
            while last + 1 < plan.parts.count, ready[plan.parts[last + 1].span.firstFrame] == nil {
                last += 1
            }
            // Retain short, newly refined intervals for the next edit.
            if part.recentlyChanged, plan.parts[last].span.range.end - part.span.range.start <= 11 { last = i }
            let tail = plan.parts[last].span
            let first = part.span.firstFrame
            let count = tail.firstFrame + tail.frameCount - first
            let span = try PreparedVideoSpan.covering(first: first, count: count, end: tail.range.end,
                                                      rate: request.project.exportSettings.frameRate)
            let advance: Progress = { [rendered] value in
                progress?((Double(rendered) + Double(count) * value) / units)
            }
            // A few prepared seconds at the start should not force the
            // remaining minutes of the project back onto a single encoder.
            var pair: [PreparedVideoFile]?
            if let split = await ParallelVideoExport.supported(request: request, dimensions: canvasSize, span: span) {
                do {
                    pair = try await renderParallelParts(split, cursors: cursors, alongside: rendered == 0 ? mix : nil,
                                                         progress: advance)
                } catch {
                    try prepareRetry(after: error)
                }
            }
            if let pair {
                files.append(contentsOf: pair)
            } else {
                let file = try await renderPart(span, directory: directory, cursors: cursors, idle: false,
                                                alongside: rendered == 0 ? mix : nil, progress: advance)
                files.append(file)
                if i == last, let key = part.key { _ = try? await cache.store(file, for: key) }
            }
            rendered += count
            i = last + 1
        }
        let start = Double(missing) / units
        try await assemble(files, to: destination, audio: audio, cursors: cursors, stage: stage) {
            progress?(start + $0 * (1 - start))
        }
        try request.assets.validateCurrentVersions()
        var validation = PreparedVideoKey.Validation()
        guard plan.parts.allSatisfy({ part in
            guard let key = part.key else { return true }
            return validation.contains(key)
        }),
              audio?.soundtrack == nil || key?.isCurrent == true else {
            throw VideoExporterError.exportFailed("预处理期间素材已变化")
        }
        return reused
    }

    private func cachedSoundtrack(_ key: PreparedMovieKey?, cache: PreparedVideoCache) async throws -> RenderedExportAudio? {
        guard !media.mixedAudioTracks.isEmpty, let key,
              let file = try? await cache.soundtrack(for: key), file.isIntact else {
            try Task.checkCancellation()
            return nil
        }
        return RenderedExportAudio(soundtrack: file)
    }

    /// A missing or unreadable soundtrack should cost one remix, never a
    /// second render of the picture sections we just finished.
    private func assemble(_ files: [PreparedVideoFile], to destination: URL, audio: RenderedExportAudio?,
                          cursors: Cursors, pacer: ExportPreparationPacer? = nil,
                          stage: @escaping @Sendable (ExportStage) -> Void = { _ in },
                          progress: Progress? = nil) async throws {
        func write(_ mix: RenderedExportAudio?) async throws {
            try await pipeline(to: destination, cursors: cursors, range: nil, audio: mix,
                               mode: .assemble(files), pacer: pacer, stage: stage, progress: progress).run()
        }
        do {
            try await write(audio)
        } catch {
            guard audio?.soundtrack != nil else { throw error }
            try prepareRetry(after: error, at: destination)
            let fresh = try await RenderedExportAudio.prepare(media: media, project: request.project,
                normalizesLoudness: request.normalizesAudioLoudness, pacer: pacer)
            try await write(fresh)
        }
    }

    /// One low-priority writer at a time. Only fully closed MP4s enter the
    /// cache, so foreground export never has to wait for an unfinished GOP.
    @discardableResult
    static func prepare(request: EditorExportRequest, cursors: Cursors, cache: PreparedVideoCache,
                        pacer: ExportPreparationPacer? = nil, playhead: TimeInterval? = nil,
                        onCoverage: (@MainActor @Sendable (PreparedVideoCoverage) -> Void)? = nil,
                        onRendering: (@MainActor @Sendable (_ saved: Int, _ rendered: Range<Int>) -> Void)? = nil) async throws -> Double {
        guard request.outputKind == .video, request.outputRange == nil else { return 0 }
        try await pacer?.waitForBudget()
        let inputs = try await VideoExporter.loadInputs(request)
        try await pacer?.waitForBudget()
        // The worker's capabilities stay fixed while the transport can
        // pause or seek. Only this kind of job may outlive a review pass.
        let reviewing = pacer?.requiresIdle == false
        guard let plan = try await cache.plan(request: request, dimensions: inputs.canvasSize,
                                              cursors: cursors.mapValues(\.metrics),
                                              pass: reviewing ? .playback : .idle) else { return 0 }
        let movieKey = try? PreparedMovieKey(plan: plan, request: request, audio: .init(inputs.media))
        if let movieKey, (try? await cache.movie(for: movieKey)) != nil {
            await onCoverage?(cache.coverage(total: plan.frameCount))
            return 1
        }
        var ready = try await cache.matches(plan)
        var frames = await cache.frameCount
        await onCoverage?(cache.coverage(total: plan.frameCount))
        func priority(_ part: PreparedVideoPlan.Part) -> Int {
            guard let playhead else { return 0 }
            let nearby = (part.span.range.start - 1...part.span.range.end + 1).contains(playhead)
            return (part.recentlyChanged ? 4 : 0) + (nearby ? 2 : 0) + (part.hasMotionPage ? 1 : 0)
        }
        let missing = plan.parts.filter { ready[$0.span.firstFrame] == nil && $0.key != nil }
        // Idle work pops from the end. Put higher priorities there and keep
        // chronological order among ties. Playback has its own live selector.
        var pending = reviewing ? missing.filter { !$0.hasMotionPage }
            : missing.reversed().sorted { priority($0) < priority($1) }
        while !pending.isEmpty {
            try Task.checkCancellation()
            let part: PreparedVideoPlan.Part
            if reviewing, let pacer {
                guard let index = try await pacer.nextSection(in: pending, canvas: inputs.canvasSize,
                                                            duration: inputs.media.plan.outputDuration) else { break }
                part = pending.remove(at: index)
            } else {
                part = pending.removeLast()
            }
            try await pacer?.waitForBudget()
            let scratch = plan.budget.partWorkspace(frames: part.span.frameCount, total: plan.frameCount)
            guard let key = part.key, key.isCurrent, try await cache.canPrepare(workspace: scratch) else { break }
            // A 4K section can take many seconds. Report frames accepted by the
            // writer without promising that an open section can be reused.
            let saved = frames
            let started = ContinuousClock.now
            let file: PreparedVideoFile
            pacer?.beginPart()
            defer { pacer?.endPart() }
            do {
                file = try await inputs.renderPart(part.span, directory: cache.workspace(), cursors: cursors,
                                                   idle: true, pacer: pacer, progress: { fraction in
                    guard let onRendering else { return }
                    // The playhead can prioritize any section, so the strip
                    // needs its actual interval, not a left-to-right fill.
                    let count = Int((fraction * Double(part.span.frameCount)).rounded())
                    guard count > 0 else { return }
                    let first = part.span.firstFrame
                    let rendered = first..<(first + min(count, part.span.frameCount))
                    Task { @MainActor in onRendering(saved, rendered) }
                })
            } catch is CancellationError where pacer?.checkpointRequested == true && !Task.isCancelled {
                // No frames submitted before losing the playback lease.
                throw ExportPreparationPacer.Yielded()
            } catch {
                // Preserve throughput on uninterrupted runs. If a long section
                // was abandoned, shorten only that interval on the next idle pass.
                if Task.isCancelled, !reviewing, started.duration(to: .now) >= .seconds(1) {
                    await cache.noteInterruption(of: key)
                }
                throw error
            }
            if file.span != part.span {
                // The shorter movie must never be stored under the original full-length key.
                guard let prefix = PreparedVideoPlan(request: request, dimensions: inputs.canvasSize,
                    cursors: cursors.mapValues(\.metrics), exactSpans: [file.span],
                    fingerprintOrigin: plan.namespace.origin)?.parts.first?.key,
                    try await cache.storePrefix(file, for: prefix, replacing: key) else { break }
            } else {
                guard try await cache.store(file, for: key) else { break }
            }
            ready[part.span.firstFrame] = file
            frames += file.span.frameCount
            await onCoverage?(cache.coverage(total: plan.frameCount))
            if pacer?.checkpointRequested == true { throw ExportPreparationPacer.Yielded() }
        }
        if !reviewing, frames == plan.frameCount, let movieKey {
            do {
                try await inputs.prepareMovie(key: movieKey, plan: plan, ready: ready, cache: cache, cursors: cursors, pacer: pacer)
                await onCoverage?(cache.coverage(total: plan.frameCount))
            } catch {
                // A failure of this optional last step leaves every picture usable.
                try Task.checkCancellation()
            }
        }
        return Double(frames) / Double(plan.frameCount)
    }

    private func prepareMovie(key: PreparedMovieKey, plan: PreparedVideoPlan, ready: [Int: PreparedVideoFile],
                              cache: PreparedVideoCache, cursors: Cursors, pacer: ExportPreparationPacer?) async throws {
        guard key.isCurrent else { return }
        let files = plan.parts.compactMap { ready[$0.span.firstFrame] }
        let seconds = media.plan.outputDuration
        let audioBytes = media.mixedAudioTracks.isEmpty ? 0 : UInt64(seconds * Double(ExportEncodingPolicy.audioBitrate) / 8)
        let pictureBytes = files.reduce(UInt64(0)) { total, file in
            let size = file.version.fileSize ?? 0
            // A leased section points at the whole previous MP4. Charge
            // only its share, even if dozens of sections use the same file.
            return total + (file.embedded ? size * UInt64(file.span.frameCount) / UInt64(plan.frameCount) : size)
        }
        let bytes = pictureBytes + audioBytes
        // Account for MP4 indices, temporary stereo PCM and the writer's
        // fast-start pass. The exact closed file is checked again on admission.
        let pcm = audioBytes > 0 ? plan.budget.pcmBytes : 0
        let writer = (bytes + bytes / 100) * 2
        // Embedded ranges already include the old audio. Don't charge it
        // twice against a fixed quota. Use the larger estimate for disk I/O.
        guard files.count == plan.parts.count, try await cache.canStoreMovie(bytes: pictureBytes) else { return }

        try await pacer?.waitForSustainedIdle()
        guard try await cache.canPrepare(workspace: writer + pcm) else { return }
        let directory = try await cache.workspace()
        let output = directory.url.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        let audio: RenderedExportAudio?
        if let cached = try await cachedSoundtrack(key, cache: cache) {
            audio = cached
        } else {
            audio = try await RenderedExportAudio.prepare(media: media, project: request.project,
                normalizesLoudness: request.normalizesAudioLoudness, pacer: pacer)
        }
        try await pacer?.waitForBudget()
        guard try await cache.canPrepare(workspace: writer) else { return }
        try await assemble(files, to: output, audio: audio, cursors: cursors, pacer: pacer)
        try Task.checkCancellation()
        try request.assets.validateCurrentVersions()
        let movie = PreparedVideoFile(directory: directory, span: key.span, url: output)
        let index = await movieIndex(at: output, key: key, cursors: cursors)
        _ = try await cache.storeMovie(movie, index: index)
    }
}
