import AppKit
import AudioToolbox
import AVFoundation
import CoreImage
import CoreText
import ImageIO
import RecorderCore
import UniformTypeIdentifiers

/// Use the same settings for insertion and slider reset. A short
/// excerpt reserves part of its duration at full level between the two fades.
struct EditorAudioClipDefaults {
    let volume: Double
    let fadeIn: TimeInterval
    let fadeOut: TimeInterval

    init(kind: AudioClipKind, scoreDuration: TimeInterval = .infinity) {
        if kind == .voiceover {
            volume = 0.9
            fadeIn = 0.015
            fadeOut = 0.04
            return
        }
        let music = kind == .music
        volume = music ? 0.4 : 0.9
        fadeIn = music ? min(0.8, scoreDuration / 4) : 0
        fadeOut = music ? min(1.5, scoreDuration / 3) : 0
    }

    init(_ clip: AudioClip) {
        self.init(kind: clip.kind, scoreDuration: clip.timing.duration)
    }
}

extension EditorStore {
    /// EDT-054: music or effect at the playhead, as long as the file allows.
    func addAudioClip(sourcePath: String, kind: AudioClipKind, at time: TimeInterval, outputDuration: TimeInterval,
                      sourceRange: ClosedRange<TimeInterval>? = nil, lane: Int? = nil) throws -> UUID {
        let fileDuration = Self.mediaFileDurationSeconds(at: ProjectFiles.url(sourcePath))
        let whole = fileDuration.isFinite && fileDuration > 0 ? fileDuration : sourceRange?.upperBound ?? 10
        let range = try AudioDropPlacement.sourceSpan(sourceRange, duration: whole)
        let wanted = range.upperBound - range.lowerBound
        let timing = AudioDropPlacement.timing(at: time, length: wanted, duration: outputDuration)
        let defaults = EditorAudioClipDefaults(kind: kind, scoreDuration: timing.duration)
        var clip = AudioClip(
            timing: timing,
            sourcePath: sourcePath,
            sourceStart: range.lowerBound,
            volume: defaults.volume, fadeIn: defaults.fadeIn, fadeOut: defaults.fadeOut,
            kind: kind
        )
        var timeline = project.timeline
        // Prefer the previewed row. Recheck overlap now that the file's
        // exact duration is known. The store validates track locks on commit.
        clip.lane = AudioDropPlacement.lane(for: clip.timing, preferred: lane ?? clip.lane,
            clips: timeline.audioClips, locks: lane == nil ? [] : trackLocks.tracks)
        timeline.audioClips.append(clip)
        let title: String = switch kind {
        case .music: "添加音乐"
        case .voiceover: "添加旁白"
        case .effect: "添加音效"
        }
        try replaceTimeline(with: timeline, actionName: title)
        selection = .audioClip(clip.id)
        return clip.id
    }

    private static func mediaFileDurationSeconds(at url: URL) -> TimeInterval {
        if let audioFile = try? AVAudioFile(forReading: url),
           audioFile.fileFormat.sampleRate > 0 {
            return Double(audioFile.length) / audioFile.fileFormat.sampleRate
        }
        var audioFileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFileID) == noErr,
              let audioFileID else { return 0 }
        defer { AudioFileClose(audioFileID) }
        var duration: TimeInterval = 0
        var size = UInt32(MemoryLayout<TimeInterval>.size)
        let status = AudioFileGetProperty(audioFileID, kAudioFilePropertyEstimatedDuration, &size, &duration)
        return status == noErr ? duration : 0
    }

    func importAssetForPlacement(_ path: String) throws -> MediaAsset {
        guard let asset = importMediaAssets([ProjectFiles.url(path)], keepingInProject: true).first else {
            throw CocoaError(.fileReadUnknown)
        }
        return asset
    }

    /// Ordinary imports and favorite videos reference the existing file.
    @discardableResult
    func importMediaAssets(_ urls: [URL], library: AssetLibrary? = nil, keepingInProject: Bool = false,
                           into folderID: UUID? = nil) -> [MediaAsset] {
        let recordingProjects = urls.filter { $0.pathExtension.lowercased() == "dogscproject" }
        let files = urls.filter { $0.pathExtension.lowercased() != "dogscproject" }
        var timeline = project.timeline
        let result = stageMediaAssets(files, in: &timeline, library: library, keepingInProject: keepingInProject)
        if let folderID { timeline.mediaFolders.move(Set(result.map(\.id)), to: folderID) }
        if timeline != project.timeline { try? replaceTimeline(with: timeline, actionName: "导入素材") }
        if !recordingProjects.isEmpty { requestRecordingImports(recordingProjects, nil) }
        return result
    }

    /// Reuse bin entries in input order. A timeline drop can commit its new
    /// references and clips together instead of publishing a partial import.
    func stageMediaAssets(_ urls: [URL], in timeline: inout ProjectTimeline, library: AssetLibrary? = nil,
                          keepingInProject: Bool = false) -> [MediaAsset] {
        var result: [MediaAsset] = []
        let local = library ?? ProjectFiles.package.map { AssetLibrary.projectAssets(in: $0) }
        for input in urls {
            var url = input
            let isShared = AssetLibrary.isSharedMedia(input)
            guard let kind = isShared ? AssetLibrary.sharedMediaKind(input) : MediaAssetKind.kind(forExtension: input.pathExtension) else { continue }
            let external = ProjectFiles.portable(input.path).hasPrefix("/")
            let favorite = library == nil && external ? AssetLibrary.shared.entries.first {
                $0.favorite && $0.references(input.path)
            } : nil
            // An explicit "keep in project" request and editable HTML packages
            // still need local ownership. Dragging an existing video does not.
            let copyFavorite = favorite != nil && kind != .video
            if external && (keepingInProject || isShared || copyFavorite || MotionTemplateLibrary.contains(input)) {
                guard let local else { continue }
                do {
                    let sharedSource = isShared ? AssetLibrary.sharedMedia.entries.first { $0.references(input.path) } : nil
                    let kept = try local.keepCopy(of: input, kind: kind, name: favorite?.name ?? input.lastPathComponent,
                                                 remote: sharedSource?.remoteSource ?? favorite?.remoteSource)
                    url = URL(fileURLWithPath: kept.path)
                } catch {
                    reportError?(appErrorDescription(error))
                    continue
                }
            }
            let stored = ProjectFiles.portable(url.path)
            if HTMLMotion.isHTMLMotion(url.path), let entry = local?.motionEntry(for: url.path) {
                let file = HTMLMotionEditing.File(url: url, entry: entry, reused: true)
                let id = HTMLMotionEditing.register(file, in: &timeline, replacing: input)
                if let asset = timeline.mediaAssets.first(where: { $0.id == id }) { result.append(asset) }
                continue
            }
            if let existing = timeline.mediaAssets.first(where: { $0.path == stored || ProjectFiles.resolve($0.path) == url.path }) {
                result.append(existing)
                continue
            }
            if url != input, let index = timeline.mediaAssets.firstIndex(where: { ProjectFiles.url($0.path) == input }) {
                timeline.mediaAssets[index].path = stored
                result.append(timeline.mediaAssets[index])
                continue
            }
            let asset = MediaAsset(path: stored, kind: kind, name: favorite?.name ?? url.lastPathComponent)
            timeline.mediaAssets.append(asset)
            result.append(asset)
        }
        return result
    }

    /// EDT-054: inserts a video (or a still image, as a generated still
    /// video) into the main track at an output time; the programme grows and
    /// everything after it moves later.
    /// `sourceRange` is the span of the file to insert; nil inserts all of it.
    /// A still has no span, and a main-track HTML motion plays from its own
    /// start, so there the marks only say how long the card runs.
    func insertOnMainTrack(_ asset: MediaAsset, at time: TimeInterval, sourceDurations: [UUID: TimeInterval],
                           sourceRange: ClosedRange<TimeInterval>? = nil) async throws {
        let path: String
        let fileDuration: TimeInterval
        let length: TimeInterval
        let marked = sourceRange.map { max($0.upperBound - $0.lowerBound, 0.1) }
        var imagePath: String?
        var aspectRatio: Double?
        switch asset.kind {
        case .video:
            path = asset.path
            fileDuration = try await OverlayVideoSource.end(of: ProjectFiles.url(path))
            length = sourceRange.map { $0.upperBound - $0.lowerBound } ?? fileDuration
        case .image:
            guard let package = ProjectFiles.package else { return }
            let imageURL = ProjectFiles.url(asset.path)
            let information = await Task.detached(priority: .userInitiated) {
                let information = ImageMediaFrameCache.shared.information(at: imageURL)
                _ = ImageMediaFrameCache.shared.frame(at: imageURL, time: 0)
                return information
            }.value
            guard let information else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let still = try await StillVideoMaker.makeImageStandIn(into: package.appendingPathComponent("Inserted", isDirectory: true))
            path = ProjectFiles.portable(still.path)
            imagePath = asset.path
            aspectRatio = information.aspectRatio
            fileDuration = StillVideoMaker.fileDuration
            length = 3
        case .animation:
            guard HTMLMotion.isHTMLMotion(asset.path) else { return }
            let declared = HTMLMotion.declaredDuration(path: ProjectFiles.resolve(asset.path)) ?? 3
            let duration = marked ?? (declared.isFinite && declared > 0 ? max(declared, 0.2) : 3)
            _ = try await insertHTMLMotionOnMainTrack(path: asset.path, name: asset.name, at: time,
                duration: duration, usesFrameStyle: false, sound: nil, sourceDurations: sourceDurations,
                sourceStart: sourceRange?.lowerBound ?? 0, fileDuration: max(declared, sourceRange?.upperBound ?? 0))
            return
        default:
            return
        }
        guard fileDuration.isFinite, fileDuration > 0 else { return }
        if imagePath == nil,
           let track = try? await AVURLAsset(url: ProjectFiles.url(path)).loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
            let displayed = CGRect(origin: .zero, size: size).applying(transform)
            if abs(displayed.height) > 0 { aspectRatio = abs(displayed.width / displayed.height) }
        }
        let id = UUID()
        let timeline = try ProjectTimelineEditing.insertMediaSegment(
            in: project.timeline,
            media: InsertedMedia(path: path, fileDuration: fileDuration, name: asset.name,
                sourceAspectRatio: aspectRatio, imagePath: imagePath),
            atOutputTime: time,
            duration: length,
            newSegmentID: id,
            sourceDurations: sourceDurations,
            // A still stands in for itself, so only a real file has an in point.
            sourceStart: imagePath == nil ? max(sourceRange?.lowerBound ?? 0, 0) : 0
        )
        try replaceTimeline(with: timeline, actionName: "插入到主轨")
        selection = .primarySegment(id)
    }

    /// EDT-067: a black (or solid colour) card on the main track. Everything
    /// after it — subtitles, music, overlays, camera moves — moves later.
    @discardableResult
    func insertBlackOnMainTrack(at time: TimeInterval, duration: TimeInterval = 2, sourceDurations: [UUID: TimeInterval]) async throws -> UUID? {
        guard let package = ProjectFiles.package else { return nil }
        let file = try await StillVideoMaker.makeSolid(color: CGColor(gray: 0, alpha: 1),
                                                       into: package.appendingPathComponent("Inserted", isDirectory: true),
                                                       duration: StillVideoMaker.fileDuration)
        return try insertMedia(InsertedMedia(path: ProjectFiles.portable(file.path), fileDuration: StillVideoMaker.fileDuration,
                                      name: appLocalized("黑场")),
                        at: time, duration: duration, sourceDurations: sourceDurations, actionName: "插入黑场")
    }

    /// EDT-071: an HTML motion on the main track, drawn live from its page in
    /// preview and export (no video is rendered), so its fields stay
    /// editable. A black stand-in gives the span its video track; the sound,
    /// if any, is the clip's own file and moves with it.
    func insertHTMLMotionOnMainTrack(path: String, name: String, at time: TimeInterval, duration: TimeInterval,
                                     usesFrameStyle: Bool, sound: URL?, sourceDurations: [UUID: TimeInterval],
                                     sourceStart: Double = 0, fileDuration: Double? = nil) async throws -> UUID {
        let (media, file) = try await prepareHTMLMedia(path: path, name: name, duration: duration,
            usesFrameStyle: usesFrameStyle, sound: sound, sourceStart: sourceStart, fileDuration: fileDuration)
        do {
            return try insertMedia(media, at: time, duration: duration, sourceDurations: sourceDurations,
                                   actionName: "插入开场", sourceStart: sourceStart)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func prepareHTMLMedia(path: String, name: String, duration: TimeInterval, usesFrameStyle: Bool,
                          sound: URL?, sourceStart: Double, fileDuration: Double?) async throws -> (InsertedMedia, URL) {
        guard let package = ProjectFiles.package else { throw CocoaError(.fileNoSuchFile) }
        let folder = package.appendingPathComponent("Inserted", isDirectory: true)
        let fullDuration = max(fileDuration ?? duration, sourceStart + duration)
        let soundtrack = try HTMLMotion.placementSound(at: path, override: sound)
        let standIn = try await StillVideoMaker.makeSolid(color: CGColor(gray: 0, alpha: 1), into: folder,
                                                          duration: max(fullDuration, 0.2) + 0.1)
        do {
            try Task.checkCancellation()
            guard package == ProjectFiles.package else { throw RecordingImportError.changed }
        } catch {
            try? FileManager.default.removeItem(at: standIn)
            throw error
        }
        var media = InsertedMedia(path: ProjectFiles.portable(standIn.path), fileDuration: fullDuration,
            name: name, usesFrameStyle: usesFrameStyle, motionPath: ProjectFiles.portable(path), soundPath: soundtrack?.path)
        media.transferSound = soundtrack
        media.cameraSlot = HTMLMotion.cameraSlot(at: path)
        return (media, standIn)
    }

    /// EDT-071: one field of a main-track HTML motion (nil restores the
    /// page's own value).
    func setInsertedMotionProperty(_ id: UUID, name: String, value: AnimationPropertyValue?) {
        commitTimelineEdit(self, action: "调整动效参数") { timeline in
            guard case var .edited(segments) = timeline.sourceSequence,
                  let index = segments.firstIndex(where: { $0.id == id }), segments[index].media?.motionPath != nil else { return }
            segments[index].media?.properties[name] = value
            timeline.sourceSequence = .edited(segments)
        }
    }

    @discardableResult
    private func insertMedia(_ media: InsertedMedia, at time: TimeInterval, duration: TimeInterval,
                             sourceDurations: [UUID: TimeInterval], actionName: String, sourceStart: Double = 0) throws -> UUID {
        let id = UUID()
        let timeline = try ProjectTimelineEditing.insertMediaSegment(
            in: project.timeline, media: media, atOutputTime: time, duration: duration,
            newSegmentID: id, sourceDurations: sourceDurations, sourceStart: sourceStart)
        try replaceTimeline(with: timeline, actionName: actionName)
        selection = .primarySegment(id)
        return id
    }

    /// EDT-067: whether a main-track insert fills the canvas or sits inside
    /// the recording's frame styling.
    func setInsertedSegmentUsesFrameStyle(_ id: UUID, _ value: Bool) {
        guard case var .edited(segments) = project.timeline.sourceSequence,
              let index = segments.firstIndex(where: { $0.id == id }), segments[index].media != nil else { return }
        segments[index].media?.usesFrameStyle = value
        var timeline = project.timeline
        timeline.sourceSequence = .edited(segments)
        try? replaceTimeline(with: timeline, actionName: value ? "应用画面样式" : "全屏显示")
    }

    /// EDT-054: an overlay video at the playhead, sized to its own aspect.
    func addVideoClip(sourcePath: String, at time: TimeInterval, outputDuration: TimeInterval,
                      sourceRange: ClosedRange<TimeInterval>? = nil, configure: (inout VideoClip) -> Void = { _ in }) async throws -> UUID {
        let original = project.timeline
        let package = ProjectFiles.package
        let asset = AVURLAsset(url: ProjectFiles.url(sourcePath))
        let fileDuration = try await OverlayVideoSource.end(of: asset.url)
        var aspect = 9.0 / 16.0
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let rect = CGRect(origin: .zero, size: size).applying(transform)
            if rect.width > 0 { aspect = abs(rect.height) / abs(rect.width) }
        }
        guard project.timeline == original, ProjectFiles.package == package else { throw RecordingImportError.changed }
        return try insertVideoOverlay(sourcePath: sourcePath, at: time, outputDuration: outputDuration,
            sourceRange: sourceRange, fileDuration: fileDuration, aspect: aspect, configure: configure)
    }

    @discardableResult
    func addRecordingOverlay(_ sourceID: UUID, at time: TimeInterval, outputDuration: TimeInterval,
                             lane: EditorDropLane, sourceRange: ClosedRange<TimeInterval>?) async throws -> UUID {
        guard let source = project.source(sourceID) else { throw RecordingImportError.missingRecording }
        let original = project.timeline
        let generation = recordingImportGeneration
        let package = ProjectFiles.package
        let (tracks, plan) = try await source.loadTracksAndPlan(includingCamera: false)
        guard project.timeline == original, project.source(sourceID) == source,
              generation == recordingImportGeneration, package == ProjectFiles.package else { throw RecordingImportError.changed }
        let size = tracks.screen.displaySize ?? CGSize(width: 1920, height: 1080)
        let sound = VideoAudioAttachment.recordingAudio(plan: plan, audio: project.audio)
        return try insertVideoOverlay(sourcePath: source.media.screen.relativePath, at: time,
            outputDuration: outputDuration, sourceRange: sourceRange, fileDuration: plan.outputDuration,
            aspect: Double(size.height / size.width)) { clip in
                clip.recordingSourceID = sourceID
                clip.videoAudio = sound
                if case let .layer(n) = lane { clip.layerIndex = n }
            }
    }

    private func insertVideoOverlay(sourcePath: String, at time: TimeInterval, outputDuration: TimeInterval,
                                    sourceRange: ClosedRange<TimeInterval>?, fileDuration: Double, aspect: Double,
                                    configure: (inout VideoClip) -> Void) throws -> UUID {
        let start = min(max(time, 0), max(outputDuration - 0.25, 0))
        let sourceStart = max(sourceRange?.lowerBound ?? 0, 0)
        let sourceEnd = min(sourceRange?.upperBound ?? fileDuration, fileDuration)
        let length = min(sourceEnd - sourceStart, outputDuration - start)
        guard length > 0 else { throw VideoSourceError.invalidRange(name: URL(fileURLWithPath: sourcePath).lastPathComponent) }
        let canvasAspect = PreviewCanvasMetrics.latestSize.map { Double($0.height / max($0.width, 1)) } ?? (9.0 / 16.0)
        // Full width when it fits the frame, otherwise full height.
        let width = aspect <= canvasAspect ? 1 : canvasAspect / aspect
        let timing = OverlayTiming(startTime: start, duration: length)
        var clip = VideoClip(
            timing: timing,
            sourcePath: sourcePath,
            sourceStart: sourceStart,
            width: width,
            aspect: aspect,
            layerIndex: project.timeline.visualLayer(for: timing)
        )
        clip.cameraMode = AppPreferences.newVideoCameraMode()
        clip.sourceFileEnd = fileDuration
        configure(&clip)
        try clip.validateSourceRange()
        var timeline = project.timeline
        timeline.videoClips.append(clip)
        try replaceTimeline(with: timeline, actionName: "添加视频")
        selection = .videoClip(clip.id)
        return clip.id
    }

    func setOverlayPlaybackRate(_ rate: Double, id: UUID) throws {
        var timeline = project.timeline
        guard let i = timeline.videoClips.firstIndex(where: { $0.id == id }) else { return }
        try timeline.videoClips[i].setPlaybackRate(rate)
        let end = outputDuration()
        guard end <= 0 || timeline.videoClips[i].timing.endTime <= end + 0.000_001 else {
            throw VideoSourceError.insufficientTimeline
        }
        timeline.organizeVisualLayers()
        try replaceTimeline(with: timeline, actionName: "调整片段速度")
    }

    func setVideoCameraAbove(_ above: Bool, clipID: UUID, defaults: UserDefaults = .standard) throws {
        var timeline = project.timeline
        guard let index = timeline.videoClips.firstIndex(where: { $0.id == clipID }) else { return }
        timeline.videoClips[index].cameraMode = above ? .pictureInPicture : .videoInFront
        try replaceTimeline(with: timeline, actionName: "调整叠放顺序")
        AppPreferences.rememberVideoCameraAbove(above, in: defaults)
    }

    /// Replaces every subtitle at once (AI generation, SRT import).
    func replaceSubtitles(_ cues: [SubtitleCue], actionName: String = "更新字幕") throws {
        var timeline = project.timeline
        if timeline.subtitleCues.isEmpty, !cues.isEmpty, timeline.subtitleStyle == .legacyDefault {
            timeline.subtitleStyle = SubtitleStyle()
        }
        timeline.subtitleCues = cues.sorted { $0.timing.startTime < $1.timing.startTime }
        try replaceTimeline(with: timeline, actionName: actionName)
        if let first = timeline.subtitleCues.first { selection = .subtitle(first.id) }
    }
}


extension ProjectTimeline {
    /// Nil denotes the explicit "all subtitles" control. Updating that
    /// control changes the requested property even on styled cues, leaving
    /// their other differences alone. An empty selection never means "all".
    mutating func updateSubtitleStyle(ids: Set<UUID>?, _ update: (inout SubtitleStyle) -> Void) {
        if ids == nil { update(&subtitleStyle) }
        for index in subtitleCues.indices {
            let cue = subtitleCues[index]
            guard ids?.contains(cue.id) ?? (cue.styleOverride != nil) else { continue }
            var next = cue.styleOverride ?? subtitleStyle
            update(&next)
            subtitleCues[index].styleOverride = next == subtitleStyle ? nil : next
        }
    }
}


/// Turns a still image into a short constant video so it can sit on the main
/// track like any other clip (and be trimmed up to `fileDuration`).
enum StillVideoMaker {
    static let fileDuration: TimeInterval = 60

    /// Only supplies a video clock. Original image/GIF pixels are composited
    /// directly, so dropping an image does not encode 60 seconds of pictures.
    static func makeImageStandIn(into folder: URL, duration: TimeInterval = fileDuration) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("image-clock-" + UUID().uuidString.prefix(8) + ".mov")
        do {
            try await writeConstantFrame(to: output, width: 16, height: 16, fps: 1, duration: duration) { context in
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// A solid colour clip (black by default), small and cheap to decode.
    static func makeSolid(color: CGColor, into folder: URL, duration: TimeInterval) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("black-" + UUID().uuidString.prefix(6) + ".mov")
        do {
            try await writeConstantFrame(to: output, width: 64, height: 64, fps: 1, duration: duration) { context in
                context.setFillColor(color)
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Writes a constant-frame H.264 file by rendering a single pooled pixel
    /// buffer once and reusing it read-only for every timestamp.
    private static func writeConstantFrame(
        to output: URL,
        width: Int,
        height: Int,
        fps: Int32,
        duration: TimeInterval,
        codec: AVVideoCodecType = .h264,
        draw: (CGContext) -> Void
    ) async throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        } else {
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        }
        guard let sharedBuffer = buffer else { throw CocoaError(.fileWriteUnknown) }
        CVPixelBufferLockBaseAddress(sharedBuffer, [])
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(sharedBuffer), width: width, height: height,
                                   bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(sharedBuffer),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            draw(context)
        }
        CVPixelBufferUnlockBaseAddress(sharedBuffer, [])

        let frames = max(Int((duration * Double(fps)).rounded(.up)), 1)
        for frame in 0...frames {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard adaptor.append(sharedBuffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// One H.264 file, drawing each frame with `draw` (time in seconds).
    static func write(to output: URL, width: Int, height: Int, fps: Int32, duration: TimeInterval,
                      codec: AVVideoCodecType = .h264, draw: (CGContext, Double) -> Void) async throws {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let frames = max(Int((duration * Double(fps)).rounded(.up)), 1)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        for frame in 0...frames {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(2))
            }
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                if let pool = adaptor.pixelBufferPool {
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                } else {
                    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
                }
                guard let buffer else { throw CocoaError(.fileWriteUnknown) }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                           bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                           space: colorSpace, bitmapInfo: bitmapInfo) {
                    draw(context, Double(frame) / Double(fps))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

}
