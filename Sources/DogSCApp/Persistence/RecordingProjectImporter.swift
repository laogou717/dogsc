import AVFoundation
import Darwin
import Foundation
import RecorderCore

struct RecordingImportPreview: Identifiable, Sendable {
    let id = UUID()
    let packageURL: URL
    let project: RecorderProject
    /// Other recordings in the source bin are optional. Don't open their
    /// tracks or require them to be online to import this recording.
    let otherRecordings: [RecordingSource]
    let sourceDurations: [UUID: TimeInterval]
    let sourceSizes: [UUID: CGSize]
    let frameRate: Int
    let cameraCrops: [UUID: NormalizedCrop]
    let fileVersions: [String: EditorMediaFileVersion]
    let outputDuration: TimeInterval
    var name: String { EditorProjectIdentity(packageURL: packageURL).displayTitle(for: project.title) }
    var hasCamera: Bool { project.sources.contains { $0.media.camera != nil } }
    var hasMicrophone: Bool { project.sources.contains { $0.media.microphone != nil } }
}

struct RecordingImportBatch: Identifiable, Sendable {
    let id = UUID()
    let previews: [RecordingImportPreview]
}

enum RecordingImportError: LocalizedError {
    case missingFile(String), changed, sameProject, missingRecording
    var errorDescription: String? {
        switch self {
        case let .missingFile(path): String(format: appLocalized("导入失败，找不到素材：%@"), path)
        case .changed: appLocalized("项目或素材已发生变化，请重新导入。")
        case .sameProject: appLocalized("请选择当前项目之外的录屏项目。")
        case .missingRecording: appLocalized("这个项目没有可导入的录制。")
        }
    }
}

struct PreparedRecordingImport: Sendable {
    let project: RecorderProject
    let createdDirectory: URL?
    let revealID: UUID
    let sourceDurations: [UUID: TimeInterval]
    func discard() { if let createdDirectory { try? FileManager.default.removeItem(at: createdDirectory) } }
}

struct PreparedRecordingImportBatch: Sendable {
    let project: RecorderProject
    let createdDirectories: [URL]
    let firstSourceID: UUID?
    func discard() {
        for directory in createdDirectories { try? FileManager.default.removeItem(at: directory) }
    }
}

/// What copying a recording into the project will actually cost. On one APFS
/// volume a copy clones blocks and costs almost nothing, so only a
/// cross-volume import is worth warning about.
struct RecordingImportCopyCost: Equatable, Sendable {
    var crossesVolumes = false
    var bytes: Int64 = 0
}

/// Match the actual recording tracks. Local source UUIDs and copy paths change
/// at import, and primaryID is the same in every project.
private struct RecordingImportSelection {
    let ids: [UUID: UUID]
    let newSources: [UUID]
    var alreadyImported: Bool { newSources.isEmpty }

    init(_ incoming: RecorderProject, from package: URL, into current: RecorderProject, packageURL: URL) throws {
        func tracks(_ source: RecordingSource, in package: URL) throws -> [URL?] {
            let media = source.media
            return try [media.screen, media.camera, media.microphone, media.pointerEvents].map { reference in
                guard let reference else { return nil }
                guard let file = ProjectStore.resolveMediaPath(reference.relativePath, session: RecordingSession(packageURL: package)) else {
                    throw RecordingImportError.missingFile(reference.relativePath)
                }
                return file.resolvingSymlinksInPath()
            }
        }
        var candidates = current.sources.compactMap { source in
            (try? tracks(source, in: packageURL)).map { (source.id, $0) }
        }
        var ids: [UUID: UUID] = [:]
        var newSources: [UUID] = []
        for source in incoming.sources {
            try Task.checkCancellation()
            let files = try tracks(source, in: package)
            if let match = candidates.first(where: { files.elementsEqual($0.1, by: Self.sameFile) }) {
                ids[source.id] = match.0
            } else {
                let id = UUID()
                ids[source.id] = id
                newSources.append(source.id)
                candidates.append((id, files))
            }
        }
        self.ids = ids
        self.newSources = newSources
    }

    private static func sameFile(_ lhs: URL?, _ rhs: URL?) -> Bool {
        if lhs == rhs { return true }
        guard let lhs, let rhs else { return false }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .volumeURLKey, .fileContentIdentifierKey]
        guard let a = try? lhs.resourceValues(forKeys: keys), let b = try? rhs.resourceValues(forKeys: keys),
              a.fileSize == b.fileSize else { return false }
        // APFS clones share a content identifier on their volume until changed.
        if let volume = a.volume, volume == b.volume, let content = a.fileContentIdentifier,
           content != 0, content == b.fileContentIdentifier { return true }
        return FileManager.default.contentsEqual(atPath: lhs.path, andPath: rhs.path)
    }
}

enum RecordingProjectImporter {
    struct RecentRecording: Sendable {
        let url: URL
        let duration: Double
        let existingID: UUID?
    }

    /// Never open the source project in the editor or decode pointer streams
    /// just to populate the shelf. Match the same tracks as the actual import.
    static func recentRecording(at url: URL, in current: RecorderProject, destination: URL) async throws -> RecentRecording {
        let loaded = try ProjectStore.loadProject(at: url, readOnly: true)
        var project = loaded.project
        guard let media = project.media else { throw RecordingImportError.missingRecording }
        project.additionalSources = []
        let file = project.capture.source == .cameraOnly ? (media.camera ?? media.screen) : media.screen
        guard let movie = ProjectStore.resolveMediaPath(file.relativePath, session: loaded.session) else {
            throw RecordingImportError.missingFile(file.relativePath)
        }
        let selection = try RecordingImportSelection(project, from: url, into: current, packageURL: destination)
        try Task.checkCancellation()
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw RecordingImportError.missingRecording }
        return RecentRecording(url: movie, duration: duration,
            existingID: selection.alreadyImported ? selection.ids[RecordingSource.primaryID] : nil)
    }


    /// Prepare the complete batch before committing a single undoable edit.
    /// A failed or cancelled member removes every new directory in the batch.
    static func prepareBatch(_ previews: [RecordingImportPreview], into current: RecorderProject,
                             packageURL: URL, sourceDurations: [UUID: TimeInterval],
                             options: RecordingProjectImportOptions) async throws -> PreparedRecordingImportBatch {
        guard !previews.isEmpty else { throw RecordingImportError.missingRecording }
        let selected = options.includesOtherRecordings ? try await includingOtherRecordings(previews) : previews
        var project = current
        var durations = sourceDurations
        var directories: [URL] = []
        var firstSourceID: UUID?
        do {
            for preview in selected {
                try Task.checkCancellation()
                let prepared = try await prepare(preview, into: project, packageURL: packageURL,
                    sourceDurations: durations, options: options)
                if let directory = prepared.createdDirectory { directories.append(directory) }
                project = prepared.project
                durations = prepared.sourceDurations
                firstSourceID = firstSourceID ?? prepared.revealID
            }
            try Task.checkCancellation()
            for preview in selected { try verify(preview.fileVersions) }
            return PreparedRecordingImportBatch(project: project, createdDirectories: directories,
                firstSourceID: project.additionalSources.dropFirst(current.additionalSources.count).first?.id ?? firstSourceID)
        } catch {
            for directory in directories { try? FileManager.default.removeItem(at: directory) }
            throw error
        }
    }

    /// Show the additional storage required for copies on another volume.
    static func copyCost(of previews: [RecordingImportPreview], into destination: URL?,
                         includingOthers: Bool = false) -> RecordingImportCopyCost {
        // The device a path sits on is exactly what decides whether
        // clonefile can share blocks instead of writing them again.
        func volume(_ url: URL) -> dev_t? {
            var url = url.standardizedFileURL
            var info = stat()
            while stat(url.path, &info) != 0 {
                guard url.pathComponents.count > 1 else { return nil }
                url = url.deletingLastPathComponent()
            }
            return info.st_dev
        }
        guard let destination, let target = volume(destination) else { return RecordingImportCopyCost() }
        var cost = RecordingImportCopyCost()
        var counted = Set<URL>()
        for preview in previews {
            let session = RecordingSession(packageURL: preview.packageURL)
            for source in preview.project.sources + (includingOthers ? preview.otherRecordings : []) {
                let media = source.media
                for reference in [media.screen, media.camera, media.microphone, media.pointerEvents] {
                    guard let reference,
                          let file = ProjectStore.resolveMediaPath(reference.relativePath, session: session),
                          counted.insert(file).inserted, volume(file) != target,
                          let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]) else { continue }
                    cost.crossesVolumes = true
                    cost.bytes += Int64(values.totalFileAllocatedSize ?? 0)
                }
            }
        }
        return cost
    }

    enum Candidate {
        case existing(UUID)
        case new(RecordingImportPreview)
    }

    /// Read-only: neither source migrations, locks nor recent-project history
    /// are written. Future schema rejection follows the normal opening path.
    static func inspect(_ url: URL, includingOthers: Bool = false) async throws -> RecordingImportPreview {
        let candidate = try await inspect(url, existingIn: nil, destination: nil, includingOthers: includingOthers)
        guard case let .new(preview) = candidate else { throw RecordingImportError.missingRecording }
        return preview
    }

    static func includingOtherRecordings(_ previews: [RecordingImportPreview]) async throws -> [RecordingImportPreview] {
        var expanded: [RecordingImportPreview] = []
        for preview in previews {
            try Task.checkCancellation()
            guard !preview.otherRecordings.isEmpty else { expanded.append(preview); continue }
            try verify(preview.fileVersions)
            let all = try await inspect(preview.packageURL, includingOthers: true)
            try verify(preview.fileVersions)
            expanded.append(all)
        }
        return expanded
    }

    static func inspect(_ url: URL, existingIn current: RecorderProject?, destination: URL?,
                        includingOthers: Bool = false) async throws -> Candidate {
        let package = url.standardizedFileURL.resolvingSymlinksInPath()
        var versions: [String: EditorMediaFileVersion] = [:]
        for name in ["project.json", "project.previous.json"] {
            let file = package.appendingPathComponent(name)
            versions[file.path] = EditorMediaFileVersion(url: file)
        }
        let loaded = try ProjectStore.loadProject(at: package, readOnly: true)
        guard loaded.project.media != nil else { throw RecordingImportError.missingRecording }
        var project = loaded.project
        project.timeline = ProjectTimeline()
        let others = includingOthers ? [] : project.additionalSources
        if !includingOthers { project.additionalSources = [] }
        if let current, let destination {
            let selection = try RecordingImportSelection(project, from: package, into: current, packageURL: destination)
            if selection.alreadyImported, let id = selection.ids[RecordingSource.primaryID],
               others.isEmpty || package == destination.standardizedFileURL.resolvingSymlinksInPath() {
                try verify(versions)
                return .existing(id)
            }
        }
        var durations: [UUID: TimeInterval] = [:]
        var sizes: [UUID: CGSize] = [:]
        var crops: [UUID: NormalizedCrop] = [:]
        var frameRate = 0
        for source in project.sources {
            try Task.checkCancellation()
            func file(_ reference: ProjectMediaReference?) throws -> URL? {
                guard let reference else { return nil }
                guard let url = ProjectStore.resolveMediaPath(reference.relativePath, session: loaded.session) else {
                    throw RecordingImportError.missingFile(reference.relativePath)
                }
                versions[url.path] = EditorMediaFileVersion(url: url)
                return url
            }
            let pointer = try file(source.media.pointerEvents)
            let events = try pointer.map { try ProjectStore.decodePointerEvents(at: $0) } ?? []
            let tracks = try await TimelinePreviewCompositionLoader.loadRecording(
                screenURL: file(source.media.screen), cameraURL: file(source.media.camera),
                microphoneURL: file(source.media.microphone), manifest: source.media,
                pointerEvents: events, cameraContentCrop: source.cameraContentCrop)
            durations[source.id] = tracks.screen.timeRange.duration.seconds
            sizes[source.id] = tracks.screen.displaySize
            if source.id == RecordingSource.primaryID {
                frameRate = Int(((try? await tracks.screen.track.load(.nominalFrameRate)) ?? 0).rounded())
            }
            crops[source.id] = tracks.cameraContentCrop
        }
        // The card represents the uncut recording, not the source project's
        // edited programme (which may reference entirely different media).
        guard let duration = durations[RecordingSource.primaryID], duration.isFinite, duration > 0 else {
            throw RecordingImportError.missingRecording
        }
        try verify(versions)
        return .new(RecordingImportPreview(packageURL: package, project: project, otherRecordings: others,
            sourceDurations: durations, sourceSizes: sizes, frameRate: frameRate, cameraCrops: crops,
            fileVersions: versions, outputDuration: duration))
    }

    static func verify(_ versions: [String: EditorMediaFileVersion]) throws {
        guard versions.allSatisfy({ EditorMediaFileVersion(url: URL(fileURLWithPath: $0.key)) == $0.value }) else {
            throw RecordingImportError.changed
        }
    }

    /// Stage only declared recording tracks. The source project's media bin,
    /// HTML dependencies and edit history stay in their own package.
    static func prepare(_ preview: RecordingImportPreview, into current: RecorderProject,
                        packageURL: URL, sourceDurations: [UUID: TimeInterval],
                        options: RecordingProjectImportOptions) async throws -> PreparedRecordingImport {
        let destination = packageURL.standardizedFileURL.resolvingSymlinksInPath()
        let source = preview.packageURL
        guard !destination.path.hasPrefix(source.path + "/"),
              !source.path.hasPrefix(destination.path + "/") else { throw RecordingImportError.sameProject }
        try verify(preview.fileVersions)
        let selection = try RecordingImportSelection(preview.project, from: source, into: current, packageURL: destination)
        guard let rootID = selection.ids[RecordingSource.primaryID] else { throw RecordingImportError.missingRecording }
        if selection.alreadyImported {
            return PreparedRecordingImport(project: current, createdDirectory: nil, revealID: rootID,
                                           sourceDurations: sourceDurations)
        }
        guard destination != source else { throw RecordingImportError.sameProject }
        let directoryID = selection.newSources.first.flatMap { selection.ids[$0] } ?? UUID()
        let ids = selection.ids.filter { selection.newSources.contains($0.key) }
        let files = RecordingImportFiles(source: source, destination: destination,
            directory: "Sources/" + directoryID.uuidString, copying: options.copiesMedia)
        do {
            var imported = preview.project
            imported.title = preview.name
            func manifest(_ original: ProjectMediaManifest) throws -> ProjectMediaManifest {
                func reference(_ original: ProjectMediaReference) throws -> ProjectMediaReference {
                    var r = original
                    r.relativePath = try files.relocate(r.relativePath)
                    r.syncAnchors = r.syncAnchors.map { MediaSyncAnchor(sourceTime: $0.sourceTime, offset: $0.offset) }
                    return r
                }
                return try ProjectMediaManifest(screen: reference(original.screen),
                    camera: original.camera.map(reference), microphone: original.microphone.map(reference),
                    pointerEvents: original.pointerEvents.map(reference))
            }
            if ids[RecordingSource.primaryID] == nil { imported.media = nil }
            imported.additionalSources.removeAll { ids[$0.id] == nil }
            imported.media = try imported.media.map(manifest)
            for i in imported.additionalSources.indices {
                imported.additionalSources[i].media = try manifest(imported.additionalSources[i].media)
                imported.additionalSources[i].cameraContentCrop = preview.cameraCrops[imported.additionalSources[i].id]
            }
            try Task.checkCancellation()
            var result = try RecordingProjectImport.adding(imported, into: current,
                currentDurations: sourceDurations, importedDurations: preview.sourceDurations, sourceIDs: ids)
            if ids[RecordingSource.primaryID] != nil, let index = result.additionalSources.firstIndex(where: { $0.id == rootID }) {
                result.additionalSources[index].cameraContentCrop = preview.cameraCrops[RecordingSource.primaryID]
            }
            try verify(preview.fileVersions)
            try files.publish()
            let durations = sourceDurations.merging(Dictionary(uniqueKeysWithValues: preview.sourceDurations.compactMap {
                    old, duration in ids[old].map { ($0, duration) }
                })) { _, new in new }
            return PreparedRecordingImport(project: result, createdDirectory: files.publishedURL,
                revealID: directoryID, sourceDurations: durations)
        } catch {
            files.discard()
            throw error
        }
    }
}

/// Clones each file on APFS, falling back to a real copy across volumes.
/// A private staging directory is published only after every required file
/// and the resulting project validate; undo keeps files available for redo.
private final class RecordingImportFiles {
    let source: URL
    let destination: URL
    let directory: String
    let copying: Bool
    private let staging: URL
    private var versions: [String: EditorMediaFileVersion] = [:]
    private var copied: [String: String] = [:]
    private(set) var publishedURL: URL?
    init(source: URL, destination: URL, directory: String, copying: Bool) {
        self.source = source; self.destination = destination; self.directory = directory; self.copying = copying
        staging = destination.appendingPathComponent("Sources/.import-" + UUID().uuidString)
    }
    func relocate(_ path: String) throws -> String {
        guard let url = ProjectStore.resolveMediaPath(path, session: RecordingSession(packageURL: source))?
            .resolvingSymlinksInPath() else {
            throw RecordingImportError.missingFile(path)
        }
        if let existing = copied[url.path] { return existing }
        versions[url.path] = EditorMediaFileVersion(url: url)
        guard copying else { return url.path }
        try Task.checkCancellation()
        guard FileManager.default.isReadableFile(atPath: url.path),
              (try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true else {
            throw RecordingImportError.missingFile(url.lastPathComponent)
        }
        // Never reproduce previous Sources/.../Project chains or absolute
        // user paths. Equal basenames from distinct recordings stay separate.
        let prefix = url.deletingLastPathComponent().path == source.path ? "Project" : "Project/tracks/\(copied.count)"
        let relative = prefix + "/" + url.lastPathComponent
        let target = staging.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if clonefile(url.path, target.path, 0) != 0 { try FileManager.default.copyItem(at: url, to: target) }
        let result = directory + "/" + relative
        copied[url.path] = result
        return result
    }

    func publish() throws {
        try RecordingProjectImporter.verify(versions)
        guard copying else { return }
        let target = destination.appendingPathComponent(directory)
        try FileManager.default.moveItem(at: staging, to: target)
        publishedURL = target
    }
    func discard() {
        try? FileManager.default.removeItem(at: staging)
        if let publishedURL { try? FileManager.default.removeItem(at: publishedURL) }
    }
}

extension EditorStore {
    @discardableResult
    func importRecordingProject(_ preview: RecordingImportPreview, into packageURL: URL,
                                sourceDurations: [UUID: TimeInterval],
                                options: RecordingProjectImportOptions) async throws -> UUID? {
        try await importRecordingProjects([preview], into: packageURL,
            sourceDurations: sourceDurations, options: options)
    }

    /// One undoable step that leaves the imported recordings in the bin and
    /// reveals the first of them; placing them is the user's own next move.
    @discardableResult
    func importRecordingProjects(_ previews: [RecordingImportPreview], into packageURL: URL,
                                 sourceDurations: [UUID: TimeInterval],
                                 options: RecordingProjectImportOptions) async throws -> UUID? {
        let before = project
        let generation = recordingImportGeneration
        let prepared = try await RecordingProjectImporter.prepareBatch(previews, into: before, packageURL: packageURL,
            sourceDurations: sourceDurations, options: options)
        do {
            try Task.checkCancellation()
            guard project == before, recordingImportGeneration == generation else { throw RecordingImportError.changed }
            try replaceProject(with: prepared.project, actionName: "导入录屏项目")
            if let id = prepared.firstSourceID { revealRecording(id) }
            return prepared.firstSourceID
        } catch { prepared.discard(); throw error }
    }
}
