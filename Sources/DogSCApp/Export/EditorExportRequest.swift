import Foundation
import RecorderCore

enum ExportOutputKind: String, CaseIterable, Identifiable, Equatable, Sendable {
    case video
    case audio

    var id: Self { self }
    var fileExtension: String { self == .video ? "mp4" : "m4a" }
}

/// The visible export window chosen by the editor. A ranged export keeps the
/// project's authored timeline clock intact; only the encoded file is rebased
/// to start at zero.
enum EditorExportScope: Equatable, Sendable {
    case fullProject
    case timelineRange(MediaTimeRange, firstIndex: Int, segmentIDs: [UUID])

    var outputRange: MediaTimeRange? {
        guard case let .timelineRange(range, _, _) = self else { return nil }
        return range
    }

    /// The encoder accepts one continuous interval. Never fill gaps in a
    /// Command-click selection with footage the user did not select.
    static func selection(_ ids: Set<UUID>, in map: TimelineMap) throws -> Self {
        guard !ids.isEmpty else { throw EditorExportRequestError.emptySelection }
        let indices = map.segments.indices.filter { ids.contains(map.segments[$0].id) }
        guard indices.count == ids.count, let first = indices.first, let last = indices.last else {
            throw EditorExportRequestError.invalidOutputRange
        }
        guard last - first + 1 == indices.count else {
            throw EditorExportRequestError.discontinuousSelection
        }
        let start = map.segments[first].outputStart
        guard let range = MediaTimeRange(start: start, duration: map.segments[last].outputEnd - start) else {
            throw EditorExportRequestError.invalidOutputRange
        }
        return .timelineRange(range, firstIndex: first, segmentIDs: map.segments[first...last].map(\.id))
    }

    func validatedRange(in map: TimelineMap) throws -> MediaTimeRange? {
        guard case let .timelineRange(range, _, ids) = self else { return nil }
        guard try Self.selection(Set(ids), in: map) == self else {
            throw EditorExportRequestError.invalidOutputRange
        }
        return range
    }
}

/// One export input frozen to the exact on-disk file generation inspected by
/// the editor. Keeping URL and version together prevents a path from silently
/// resolving to replacement media after the user presses Export.
struct EditorExportAsset: Equatable, Sendable {
    let url: URL
    let version: EditorMediaFileVersion

    fileprivate init(input: EditorMediaInput) {
        url = input.url.standardizedFileURL
        version = input.version
    }

    fileprivate init(url: URL, role: ExportAssetRole) throws {
        let standardizedURL = url.standardizedFileURL
        try Self.validateExistingLocalFile(at: standardizedURL, role: role)
        self.url = standardizedURL
        version = EditorMediaFileVersion(url: standardizedURL)
    }

    func validateCurrentVersion(role: ExportAssetRole) throws {
        try Self.validateExistingLocalFile(at: url, role: role)
        guard EditorMediaFileVersion(url: url) == version else {
            throw EditorExportRequestError.assetVersionChanged(
                role: role,
                path: url.path
            )
        }
    }

    private static func validateExistingLocalFile(
        at url: URL,
        role: ExportAssetRole
    ) throws {
        guard url.isFileURL else {
            throw EditorExportRequestError.nonFileAsset(
                role: role,
                value: url.absoluteString
            )
        }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ) else {
            throw EditorExportRequestError.missingAssetFile(
                role: role,
                path: url.path
            )
        }
        guard !isDirectory.boolValue else {
            throw EditorExportRequestError.nonFileAsset(
                role: role,
                value: url.path
            )
        }
    }
}

/// Every URL needed by this particular project snapshot, paired with its file
/// version. Muted or hidden optional media is intentionally omitted so an
/// irrelevant file change cannot invalidate an otherwise deterministic job.
struct EditorExportRecordingAssets: Equatable, Sendable {
    let source: EditorExportAsset
    let camera: EditorExportAsset?
    let microphone: EditorExportAsset?

    var all: [EditorExportAsset] { [source, camera, microphone].compactMap { $0 } }
    func validateCurrentVersions() throws {
        try source.validateCurrentVersion(role: .screenRecording)
        try camera?.validateCurrentVersion(role: .cameraRecording)
        try microphone?.validateCurrentVersion(role: .microphoneRecording)
    }
}

struct EditorExportAssets: Equatable, Sendable {
    let source: EditorExportAsset
    let camera: EditorExportAsset?
    let microphone: EditorExportAsset?
    let wallpaper: EditorExportAsset?
    let sceneWallpapers: [String: EditorExportAsset]
    let stickers: [String: EditorExportAsset]
    let additionalSources: [UUID: EditorExportRecordingAssets]

    fileprivate init(
        source: EditorExportAsset,
        camera: EditorExportAsset?,
        microphone: EditorExportAsset?,
        wallpaper: EditorExportAsset?,
        sceneWallpapers: [String: EditorExportAsset] = [:],
        stickers: [String: EditorExportAsset],
        additionalSources: [UUID: EditorExportRecordingAssets] = [:]
    ) {
        self.source = source
        self.camera = camera
        self.microphone = microphone
        self.wallpaper = wallpaper
        self.sceneWallpapers = sceneWallpapers
        self.stickers = stickers
        self.additionalSources = additionalSources
    }

    /// Called once while building the request and again as the worker starts.
    /// The second check closes the gap between the editor snapshot and the
    /// background task opening its own AVAssets.
    func validateCurrentVersions() throws {
        try source.validateCurrentVersion(role: .screenRecording)
        try camera?.validateCurrentVersion(role: .cameraRecording)
        try microphone?.validateCurrentVersion(role: .microphoneRecording)
        for source in additionalSources.values { try source.validateCurrentVersions() }
        try wallpaper?.validateCurrentVersion(role: .wallpaper)
        for asset in sceneWallpapers.values { try asset.validateCurrentVersion(role: .wallpaper) }
        for sticker in stickers.values {
            try sticker.validateCurrentVersion(role: .sticker)
        }
    }

    fileprivate var inputURLs: [URL] {
        [source, camera, microphone, wallpaper]
            .compactMap { $0?.url.standardizedFileURL }
            + sceneWallpapers.values.map { $0.url.standardizedFileURL }
            + stickers.values.map { $0.url.standardizedFileURL }
            + additionalSources.values.flatMap { $0.all.map { $0.url.standardizedFileURL } }
    }
}

/// Immutable value handed across the main-actor/worker boundary. It contains
/// only Sendable value snapshots: no AVAsset, AVAssetTrack or prepared preview
/// composition is allowed to escape into the export worker.
struct EditorExportRequest: Equatable, Sendable {
    let project: RecorderProject
    let mediaPlan: ProjectTimelineMediaPlan
    let assets: EditorExportAssets
    let outputURL: URL
    let outputKind: ExportOutputKind
    let outputRange: MediaTimeRange?
    let normalizesAudioLoudness: Bool

    fileprivate init(
        project: RecorderProject,
        mediaPlan: ProjectTimelineMediaPlan,
        assets: EditorExportAssets,
        outputURL: URL,
        outputKind: ExportOutputKind,
        outputRange: MediaTimeRange?,
        normalizesAudioLoudness: Bool = true
    ) {
        self.project = project
        self.mediaPlan = mediaPlan
        self.assets = assets
        self.outputURL = outputURL
        self.outputKind = outputKind
        self.outputRange = outputRange
        self.normalizesAudioLoudness = normalizesAudioLoudness
    }
}

enum EditorExportRequestError: LocalizedError, Equatable, Sendable {
    case editorSessionMismatch(expected: EditorSessionID, actual: EditorSessionID)
    case mediaGenerationMismatch(expected: UInt64, actual: UInt64)
    case sourceSequenceMismatch
    case mediaManifestMismatch
    case missingAssetReference(ExportAssetRole)
    case missingAssetFile(role: ExportAssetRole, path: String)
    case nonFileAsset(role: ExportAssetRole, value: String)
    case assetVersionChanged(role: ExportAssetRole, path: String)
    case invalidOutputURL(String)
    case outputCollidesWithInput(String)
    case emptySelection
    case discontinuousSelection
    case invalidOutputRange

    var errorDescription: String? {
        switch self {
        case .editorSessionMismatch:
            return appLocalized("导出素材不属于当前编辑会话，请等待预览重新准备。")
        case .mediaGenerationMismatch:
            return appLocalized("导出素材已经被新的编辑代次取代，请重新导出。")
        case .sourceSequenceMismatch:
            return appLocalized("剪辑时间线已变化，请等待预览更新后重试。")
        case .mediaManifestMismatch:
            return appLocalized("项目素材清单已变化，请等待预览更新后重试。")
        case let .missingAssetReference(role):
            return String(format: appLocalized("项目需要%@素材，但当前编辑会话没有对应文件。"), appLocalized(role.displayName))
        case let .missingAssetFile(.sticker, path):
            return String(format: appLocalized("找不到图片「%@」。请在素材面板中重新关联后重试。"),
                          (path as NSString).lastPathComponent)
        case let .missingAssetFile(role, path):
            return String(format: appLocalized("%@素材不存在：%@。"), appLocalized(role.displayName), path)
        case let .nonFileAsset(role, value):
            return String(format: appLocalized("%@素材不是可用的本地文件：%@。"), appLocalized(role.displayName), value)
        case let .assetVersionChanged(role, path):
            return String(format: appLocalized("%@素材在导出前已变化：%@。请重新打开或刷新项目。"), appLocalized(role.displayName), path)
        case let .invalidOutputURL(value):
            return String(format: appLocalized("导出位置不是本地文件路径：%@。"), value)
        case let .outputCollidesWithInput(path):
            return String(format: appLocalized("导出位置不能覆盖项目素材：%@。"), path)
        case .emptySelection:
            return appLocalized("请先选择一个或多个主片段，再按 ⌥X 导出选区。")
        case .discontinuousSelection:
            return appLocalized("选中的片段不连续。请按住 ⇧ 连选相邻片段，或分次导出。")
        case .invalidOutputRange:
            return appLocalized("所选片段已经变化，无法确定有效的导出范围。请重新选择片段。")
        }
    }
}

/// The worker needs the resolved source clocks and versions, never the
/// editor's live player, mutable AVComposition or SwiftUI state.
struct EditorExportSnapshot: Sendable {
    let generation: UInt64
    let request: EditorMediaRequest
    let sources: [UUID: RecordingSourceMedia]
    let recordingMatches: [UUID: NormalizedCrop]

    init(_ media: EditorPreparedMedia) {
        generation = media.generation
        request = media.request
        sources = media.plan.sources
        recordingMatches = media.plan.recordingMatches
    }
}

struct EditorExportResources: Sendable {
    let wallpaper: URL?
    let scenes: [String: URL]
    let stickers: [String: URL]

    @MainActor init(project: RecorderProject, wallpaperURL: EditorSessionContext.WallpaperURLResolver,
                    projectURL: EditorSessionContext.ProjectAssetURLResolver) {
        wallpaper = wallpaperURL(project.canvas.backgroundSource)
        scenes = Dictionary(uniqueKeysWithValues: project.sceneBackgroundSources.compactMap { source in
            guard let key = source.sceneResourceKey, let url = wallpaperURL(source) else { return nil }
            return (key, url)
        })
        let paths = Set(project.timeline.stickerClips.map(\.relativePath))
        stickers = Dictionary(uniqueKeysWithValues: paths.compactMap { path in
            projectURL(path).map { (path, $0) }
        })
    }
}

private extension RecorderProject {
    /// A razor cut should not restart the cursor spring, camera transition,
    /// video decoder or audio mix. Only the immutable delivery snapshot can
    /// elide it. Keep individually timed attachments and real edits separate.
    func joiningContinuousTakes() -> Self {
        guard case let .edited(cuts) = timeline.sourceSequence, cuts.count > 1 else { return self }
        var result = self
        var runs: [RecordingSegment] = []
        for cut in cuts {
            if let previous = runs.last,
               previous.resolvedSourceID == cut.resolvedSourceID,
               previous.playbackRate == cut.playbackRate,
               abs(previous.sourceEnd - cut.sourceStart) < 1e-9,
               previous.crop == cut.crop, previous.sceneStyle == cut.sceneStyle,
               previous.media == cut.media, cut.media?.transferSound == nil, cut.media?.overlayOrigin == nil,
               timeline.primarySegmentAudioOverrides[cut.id]?.videoAudio == nil,
               timeline.primarySegmentAudioOverrides[previous.id] == timeline.primarySegmentAudioOverrides[cut.id] {
                runs[runs.count - 1].sourceDuration += cut.sourceDuration
                result.timeline.primarySegmentAudioOverrides[cut.id] = nil
                result.timeline.keyboardEdits?.merge(cut.id, into: previous.id)
            } else {
                runs.append(cut)
            }
        }
        if runs.count != cuts.count { result.timeline.sourceSequence = .edited(runs) }
        return result
    }
}

enum EditorExportRequestBuilder {
    static func make(
        editorSessionID: EditorSessionID,
        mediaGeneration: UInt64,
        project: RecorderProject,
        preparedMedia: EditorPreparedMedia,
        wallpaperURL: URL?,
        sceneWallpaperURLs: [String: URL] = [:],
        stickerURLs: [String: URL] = [:],
        outputURL: URL? = nil,
        outputKind: ExportOutputKind = .video,
        outputRange: MediaTimeRange? = nil,
        normalizesAudioLoudness: Bool = AppPreferences.isAudioLoudnessNormalizationEnabled
    ) throws -> EditorExportRequest {
        try make(editorSessionID: editorSessionID, mediaGeneration: mediaGeneration, project: project,
                 snapshot: EditorExportSnapshot(preparedMedia), wallpaperURL: wallpaperURL,
                 sceneWallpaperURLs: sceneWallpaperURLs, stickerURLs: stickerURLs,
                 outputURL: outputURL, outputKind: outputKind, outputRange: outputRange,
                 normalizesAudioLoudness: normalizesAudioLoudness)
    }

    static func make(
        editorSessionID: EditorSessionID,
        mediaGeneration: UInt64,
        project: RecorderProject,
        snapshot preparedMedia: EditorExportSnapshot,
        wallpaperURL: URL?,
        sceneWallpaperURLs: [String: URL] = [:],
        stickerURLs: [String: URL] = [:],
        outputURL: URL? = nil,
        outputKind: ExportOutputKind = .video,
        outputRange: MediaTimeRange? = nil,
        normalizesAudioLoudness: Bool = AppPreferences.isAudioLoudnessNormalizationEnabled
    ) throws -> EditorExportRequest {
        let preparedRequest = preparedMedia.request
        guard preparedRequest.editorSessionID == editorSessionID else {
            throw EditorExportRequestError.editorSessionMismatch(
                expected: editorSessionID,
                actual: preparedRequest.editorSessionID
            )
        }
        guard preparedMedia.generation == mediaGeneration else {
            throw EditorExportRequestError.mediaGenerationMismatch(
                expected: mediaGeneration,
                actual: preparedMedia.generation
            )
        }
        guard preparedRequest.sourceSequence.withoutSceneStyles == project.timeline.sourceSequence.withoutSceneStyles else {
            throw EditorExportRequestError.sourceSequenceMismatch
        }
        guard preparedRequest.matchesPreparationManifests(project) else {
            throw EditorExportRequestError.mediaManifestMismatch
        }
        guard project.media != nil else {
            throw EditorExportRequestError.missingAssetReference(.screenRecording)
        }

        let project = project.joiningContinuousTakes()
        var refreshedSources: [UUID: RecordingSourceMedia] = [:]
        for (id, source) in preparedMedia.sources {
            guard let manifest = project.source(id)?.media else {
                throw EditorExportRequestError.mediaManifestMismatch
            }
            refreshedSources[id] = RecordingSourceMedia(manifest: manifest,
                videoRange: source.videoRange, systemAudioRange: source.systemAudioRange,
                cameraRange: source.cameraRange, microphoneRange: source.microphoneRange,
                pointerEvents: source.pointerEvents)
        }
        var currentMediaPlan = try ProjectTimelineMediaPlan(
            sourceSequence: project.timeline.sourceSequence, sources: refreshedSources)
        currentMediaPlan.recordingMatches = preparedMedia.recordingMatches
        let validatedOutputRange: MediaTimeRange?
        if let outputRange {
            let tolerance = max(currentMediaPlan.outputDuration.ulp * 8, 0.000_001)
            let start = max(outputRange.start, 0)
            let end = min(outputRange.end, currentMediaPlan.outputDuration)
            guard outputRange.start >= -tolerance,
                  outputRange.end <= currentMediaPlan.outputDuration + tolerance,
                  let range = MediaTimeRange(start: start, duration: end - start) else {
                throw EditorExportRequestError.invalidOutputRange
            }
            validatedOutputRange = range
        } else {
            validatedOutputRange = nil
        }

        // Keep the original timeline for rendering, but only open images
        // that can contribute to this export. Collision checks stay global.
        let segments = currentMediaPlan.timelineMap.segments.filter { segment in
            guard let range = validatedOutputRange else { return true }
            return segment.outputStart < range.end && segment.outputEnd > range.start
        }
        let defaultBackground = project.canvas.backgroundSource
        let backgrounds = validatedOutputRange == nil ? project.sceneBackgroundSources
            : segments.map { $0.sceneStyle?.canvas.backgroundSource ?? defaultBackground }
        let primaryRequirements = RequiredProjectMedia(project: project, sourceID: RecordingSource.primaryID)
        let source = try requiredAsset(
            preparedRequest.source,
            role: .screenRecording
        )
        let camera = try outputKind == .video && primaryRequirements.cameraVideo
            ? requiredAsset(preparedRequest.camera, role: .cameraRecording)
            : nil
        let microphone = try primaryRequirements.microphoneAudio
            ? requiredAsset(preparedRequest.microphone, role: .microphoneRecording)
            : nil
        let wallpaper = try outputKind == .video && backgrounds.contains(defaultBackground)
            && defaultBackground.usesWallpaperMedia
            ? requiredWallpaper(at: wallpaperURL)
            : nil
        var sceneWallpapers: [String: EditorExportAsset] = [:]
        var insertedImages = Set<String>()
        var stickerPaths = Set<String>()
        if outputKind == .video {
            for source in backgrounds where source != defaultBackground {
                guard let key = source.sceneResourceKey, sceneWallpapers[key] == nil else { continue }
                sceneWallpapers[key] = try requiredWallpaper(at: sceneWallpaperURLs[key])
            }
            insertedImages = Set(segments.compactMap { $0.media?.imagePath })
            if let range = validatedOutputRange {
                stickerPaths = StickerTransitionTrack(project.timeline.stickerClips).imagePaths(overlapping: range)
            } else {
                stickerPaths = Set(project.timeline.stickerClips.map(\.relativePath))
            }
            stickerPaths.formUnion(insertedImages)
        }
        var stickers: [String: EditorExportAsset] = [:]
        stickers.reserveCapacity(stickerPaths.count)
        for relativePath in stickerPaths.sorted() {
            guard let url = stickerURLs[relativePath] ?? (insertedImages.contains(relativePath) ? ProjectFiles.url(relativePath) : nil) else {
                throw EditorExportRequestError.missingAssetFile(role: .sticker, path: relativePath)
            }
            stickers[relativePath] = try EditorExportAsset(url: url, role: .sticker)
        }
        var additionalSources: [UUID: EditorExportRecordingAssets] = [:]
        for id in TimelinePreviewCompositionLoader.referencedSourceIDs(project.timeline.sourceSequence)
            where id != RecordingSource.primaryID {
            guard let input = preparedRequest.additionalSources[id] else {
                throw EditorExportRequestError.mediaManifestMismatch
            }
            let required = RequiredProjectMedia(project: project, sourceID: id)
            additionalSources[id] = try EditorExportRecordingAssets(
                source: requiredAsset(input.screen, role: .screenRecording),
                camera: outputKind == .video && required.cameraVideo
                    ? requiredAsset(input.camera, role: .cameraRecording) : nil,
                microphone: required.microphoneAudio
                    ? requiredAsset(input.microphone, role: .microphoneRecording) : nil)
        }
        let assets = EditorExportAssets(
            source: source,
            camera: camera,
            microphone: microphone,
            wallpaper: wallpaper,
            sceneWallpapers: sceneWallpapers,
            stickers: stickers,
            additionalSources: additionalSources
        )

        // Reject a replacement that occurred after preview preparation.
        try assets.validateCurrentVersions()

        let resolvedOutputURL = try (outputURL ?? makeDefaultOutputURL(
            for: project,
            outputKind: outputKind
        ))
            .standardizedFileURL
        guard resolvedOutputURL.isFileURL else {
            throw EditorExportRequestError.invalidOutputURL(
                resolvedOutputURL.absoluteString
            )
        }
        guard resolvedOutputURL.pathExtension.lowercased()
            == outputKind.fileExtension else {
            throw EditorExportRequestError.invalidOutputURL(
                String(format: appLocalized("音视频类型与扩展名不匹配：%@"), resolvedOutputURL.path)
            )
        }
        var protectedURLs = Set(projectMediaURLs(project))
        protectedURLs.formUnion(assets.inputURLs)
        protectedURLs.formUnion(stickerURLs.values)
        protectedURLs.formUnion(sceneWallpaperURLs.values)
        if let wallpaperURL { protectedURLs.insert(wallpaperURL) }
        guard !ExportFileTransaction.collides(
            outputURL: resolvedOutputURL, inputURLs: Array(protectedURLs)
        ) else {
            throw EditorExportRequestError.outputCollidesWithInput(
                resolvedOutputURL.path
            )
        }

        return EditorExportRequest(
            project: project,
            mediaPlan: currentMediaPlan,
            assets: assets,
            outputURL: resolvedOutputURL,
            outputKind: outputKind,
            outputRange: validatedOutputRange,
            normalizesAudioLoudness: normalizesAudioLoudness
        )
    }

    /// A cold bin file or a muted track still belongs to the project. Export
    /// may skip opening it, but replacing it would destroy the original.
    private static func projectMediaURLs(_ project: RecorderProject) -> [URL] {
        var paths = Set(project.timeline.mediaAssets.map(\.path))
        for source in project.sources {
            let media = source.media
            paths.formUnion([media.screen, media.camera, media.microphone, media.pointerEvents].compactMap { $0?.relativePath })
        }
        for background in project.sceneBackgroundSources {
            switch background {
            case let .projectVideo(path), let .systemVideo(path), let .projectImage(path), let .systemImage(path):
                paths.insert(path)
            default: break
            }
        }
        paths.formUnion(project.timeline.programAudioClips(audio: project.audio).map(\.sourcePath))
        paths.formUnion(project.timeline.videoClips.map(\.sourcePath))
        paths.formUnion(project.timeline.stickerClips.map(\.relativePath))
        paths.formUnion(project.timeline.animationClips.map(\.sourcePath))
        if case let .edited(segments) = project.timeline.sourceSequence {
            for media in segments.compactMap(\.media) {
                paths.formUnion([media.path, media.motionPath, media.imagePath, media.soundPath, media.transferSound?.path].compactMap { $0 })
            }
        }
        return paths.map(ProjectFiles.url)
    }

    static func makeDefaultOutputURL(
        for project: RecorderProject,
        preferredProjectName: String? = nil,
        outputKind: ExportOutputKind = .video,
        directoryURL: URL? = nil
    ) throws -> URL {
        let folder = directoryURL ?? AppPreferences.exportDirectoryURL
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let projectName = preferredProjectName.flatMap(exportFileNameComponent)
        let baseName: String
        switch outputKind {
        case .video:
            let frameRate = project.exportSettings.frameRate
            baseName = projectName.map {
                "\($0)-\(frameRate.rawValue)fps"
            } ?? "\(appLocalized("成片"))-\(formatter.string(from: Date()))-\(frameRate.rawValue)fps"
        case .audio:
            baseName = projectName.map { "\($0)-\(appLocalized("音频"))" }
                ?? "\(appLocalized("音频"))-\(formatter.string(from: Date()))"
        }
        return try makeOutputURL(
            in: folder,
            baseName: baseName,
            outputKind: outputKind
        )
    }

    /// Filename and folder are independent UI choices, sharing the existing
    /// non-overwriting suffix policy.
    static func makeOutputURL(
        in folder: URL,
        baseName: String,
        outputKind: ExportOutputKind
    ) throws -> URL {
        guard let baseName = exportFileNameComponent(baseName) else {
            throw EditorExportRequestError.invalidOutputURL(baseName)
        }
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        var candidate = folder.appendingPathComponent(
            "\(baseName).\(outputKind.fileExtension)"
        )
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(
                "\(baseName)-\(suffix).\(outputKind.fileExtension)"
            )
            suffix += 1
        }
        return candidate
    }

    private static func exportFileNameComponent(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let forbidden = CharacterSet(charactersIn: "/:")
            .union(.newlines)
            .union(.controlCharacters)
        let pieces = trimmed.components(separatedBy: forbidden)
        let cleaned = pieces
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func requiredAsset(
        _ input: EditorMediaInput?,
        role: ExportAssetRole
    ) throws -> EditorExportAsset {
        guard let input else {
            throw EditorExportRequestError.missingAssetReference(role)
        }
        return EditorExportAsset(input: input)
    }

    private static func requiredWallpaper(
        at url: URL?
    ) throws -> EditorExportAsset {
        guard let url else {
            throw EditorExportRequestError.missingAssetReference(.wallpaper)
        }
        return try EditorExportAsset(url: url, role: .wallpaper)
    }

}
